import { socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { ByteLink, IpFamily, PeerAddress, TransportError, tightBuffer } from './ByteLink';
import { sha256Hex } from '../util/Digest';
import { platformErrorCode, describePlatformError } from '../util/Errors';
import { getLocalIpv4Interfaces, LocalInterface } from '../util/NetIF';

type DataCallback = (chunk: Uint8Array) => void;

/** Backoff between TLS dial strategies after an EINPROGRESS refusal. */
const TLS_RETRY_DELAY_MS: number = 100;

/** How many real interface addresses a TLS dial may try binding to, after the wildcard. */
const TLS_BIND_LIMIT: number = 3;

abstract class DialedLink implements ByteLink {
  protected peerAddress: PeerAddress;
  protected dataCallback: DataCallback | null = null;
  protected closedCallback: (() => void) | null = null;
  protected closed: boolean = false;

  constructor(peerAddress: PeerAddress) {
    this.peerAddress = peerAddress;
  }

  peer(): PeerAddress {
    return this.peerAddress;
  }

  onData(callback: DataCallback): void {
    this.dataCallback = callback;
  }

  onClosed(callback: () => void): void {
    this.closedCallback = callback;
  }

  protected handleChunk(message: ArrayBuffer): void {
    if (this.dataCallback !== null) {
      this.dataCallback(new Uint8Array(message));
    }
  }

  protected handleClosed(): void {
    if (this.closed) {
      return;
    }
    this.closed = true;
    if (this.closedCallback !== null) {
      this.closedCallback();
    }
  }

  async peerCertFingerprint(): Promise<string | null> {
    return null;
  }

  abstract send(data: Uint8Array): Promise<void>;

  abstract close(): Promise<void>;

  abstract isTls(): boolean;
}

class TcpDialedLink extends DialedLink {
  private conn: socket.TCPSocket;

  constructor(conn: socket.TCPSocket, peer: PeerAddress) {
    super(peer);
    this.conn = conn;
    conn.on('message', (info: socket.SocketMessageInfo) => {
      this.handleChunk(info.message);
    });
    conn.on('close', () => {
      this.handleClosed();
    });
  }

  isTls(): boolean {
    return false;
  }

  async send(data: Uint8Array): Promise<void> {
    try {
      const options: socket.TCPSendOptions = { data: tightBuffer(data) };
      await this.conn.send(options);
    } catch (e) {
      const error: BusinessError = e as BusinessError;
      throw new TransportError(`tcp send failed: ${error.message}`, error.code);
    }
  }

  async close(): Promise<void> {
    try {
      await this.conn.close();
    } catch (e) {
    }
    this.handleClosed();
  }
}

class TlsDialedLink extends DialedLink {
  private conn: socket.TLSSocket;

  constructor(conn: socket.TLSSocket, peer: PeerAddress) {
    super(peer);
    this.conn = conn;
    conn.on('message', (info: socket.SocketMessageInfo) => {
      this.handleChunk(info.message);
    });
    conn.on('close', () => {
      this.handleClosed();
    });
  }

  isTls(): boolean {
    return true;
  }

  async send(data: Uint8Array): Promise<void> {
    try {
      await this.conn.send(tightBuffer(data));
    } catch (e) {
      const error: BusinessError = e as BusinessError;
      throw new TransportError(`tls send failed: ${error.message}`, error.code);
    }
  }

  async close(): Promise<void> {
    try {
      await this.conn.close();
    } catch (e) {
    }
    this.handleClosed();
  }

  async peerCertFingerprint(): Promise<string | null> {
    try {
      const raw: socket.X509CertRawData = await this.conn.getRemoteCertificate();
      return await sha256Hex(raw.data, true);
    } catch (e) {
      return null;
    }
  }
}

export interface ClientCredentials {
  /** PEM certificate chain presented as the TLS client certificate. */
  certPem: string;
  /** PEM private key matching `certPem`. */
  keyPem: string;
  /** Password protecting the key; empty string for an unencrypted PEM. */
  keyPassword: string;
}

function withTimeout<T>(operation: Promise<T>, timeoutMs: number, label: string): Promise<T> {
  if (timeoutMs <= 0) {
    return operation;
  }
  return new Promise<T>((resolve: (value: T) => void, reject: (reason: Object) => void) => {
    const timer: number = setTimeout(() => {
      reject(new TransportError(`${label} timed out after ${timeoutMs}ms`));
    }, timeoutMs);
    operation.then((value: T) => {
      clearTimeout(timer);
      resolve(value);
    }, (reason: Object) => {
      clearTimeout(timer);
      reject(reason);
    });
  });
}

export async function connectTcp(target: PeerAddress, timeoutMs: number): Promise<ByteLink> {
  const conn: socket.TCPSocket = socket.constructTCPSocketInstance();
  const options: socket.TCPConnectOptions = {
    address: { address: target.host, port: target.port, family: target.family === 'IPv6' ? 2 : 1 },
    timeout: timeoutMs
  };
  try {
    await withTimeout(conn.connect(options), timeoutMs + 1000, `connect ${target.host}`);
  } catch (e) {
    // A socket whose connect failed or was abandoned still owns a netstack handle; the scan
    // fails hundreds of dials per pass, and leaking one each would exhaust the stack mid-run.
    try {
      await conn.close();
    } catch (closeError) {
      // The stack had already dropped it.
    }
    if (e instanceof TransportError) {
      throw e;
    }
    throw new TransportError(describePlatformError(e as Object, `connect ${target.host}`),
      platformErrorCode(e));
  }
  return new TcpDialedLink(conn, target);
}

/**
 * LocalSend peers always present self-signed, per-device certificates, so certificate-chain
 * validation is skipped and identity comes from the certificate fingerprint instead — the same
 * model the official client uses (a custom verifier that only checks the signature and dates).
 */
export async function connectTls(
  target: PeerAddress,
  credentials: ClientCredentials | null,
  timeoutMs: number
): Promise<ByteLink> {
  const wildcard: string = target.family === 'IPv6' ? '::' : '0.0.0.0';
  // Netstack builds disagree about what a TLS dial may look like: this device's TLSSocket.bind
  // rejects every address with "SSL is null", so the unbound connect goes first, then the bound
  // variants for builds that want them. Every attempt is surfaced in the thrown summary, because
  // the caller only logs the last error.
  const bindAddresses: string[] = [''];
  bindAddresses.push(...await tlsBindCandidates(wildcard));
  const failures: string[] = [];
  for (let i = 0; i < bindAddresses.length; i++) {
    const bindAddress: string | null = bindAddresses[i].length === 0 ? null : bindAddresses[i];
    try {
      return await dialTlsOnce(target, credentials, timeoutMs, bindAddress);
    } catch (e) {
      const code: number = platformErrorCode(e);
      failures.push(`${bindAddress === null ? 'no bind' : `bind ${bindAddress}:0`}: ${code}`);
      if (i === bindAddresses.length - 1) {
        throw new TransportError(`tls dial ${target.host} failed (${failures.join('; ')})`,
          code > 0 ? code : -1);
      }
      await delayPromise(TLS_RETRY_DELAY_MS);
    }
  }
  throw new TransportError(`tls dial ${target.host} failed (${failures.join('; ')})`, -1);
}

/** Bind addresses a TLS dial may try, resolved once: the wildcard, then real interface IPs. */
let bindCandidates: Promise<string[]> | null = null;

function tlsBindCandidates(wildcard: string): Promise<string[]> {
  if (bindCandidates === null) {
    bindCandidates = getLocalIpv4Interfaces().then((interfaces: LocalInterface[]): string[] => {
      const out: string[] = [wildcard];
      for (let i = 0; i < interfaces.length && i < TLS_BIND_LIMIT; i++) {
        if (interfaces[i].address !== wildcard) {
          out.push(interfaces[i].address);
        }
      }
      return out;
    }, (): string[] => [wildcard]);
  }
  return bindCandidates;
}

/** One TLS dial attempt with an explicit bind, or none when bindAddress is null. */
async function dialTlsOnce(target: PeerAddress, credentials: ClientCredentials | null,
  timeoutMs: number, bindAddress: string | null): Promise<ByteLink> {
  const conn: socket.TLSSocket = socket.constructTLSSocketInstance();
  try {
    const secureOptions: socket.TLSSecureOptions = {
      protocols: [socket.Protocol.TLSv12, socket.Protocol.TLSv13],
      useRemoteCipherPrefer: true
    };
    if (credentials !== null) {
      secureOptions.cert = credentials.certPem;
      secureOptions.key = credentials.keyPem;
      secureOptions.password = credentials.keyPassword;
    }
    const address: socket.NetAddress = {
      address: target.host,
      port: target.port,
      family: target.family === 'IPv6' ? 2 : 1
    };
    if (bindAddress !== null) {
      try {
        await conn.bind({ address: bindAddress, port: 0 });
      } catch (e) {
        const error: BusinessError = e as BusinessError;
        throw new TransportError(`tls bind failed: ${error.message}`, error.code);
      }
    }
    const options: socket.TLSConnectOptions = {
      address: address,
      secureOptions: secureOptions,
      ALPNProtocols: ['http/1.1'],
      skipRemoteValidation: true,
      timeout: timeoutMs
    };
    await withTimeout(conn.connect(options), timeoutMs + 1000, `tls connect ${target.host}`);
    return new TlsDialedLink(conn, target);
  } catch (e) {
    // A TLS socket whose dial failed or was abandoned still owns a netstack handle; one scan
    // fails hundreds of dials, and leaking one each would exhaust the stack mid-run.
    try {
      await conn.close();
    } catch (closeError) {
      // The stack had already dropped it.
    }
    if (e instanceof TransportError) {
      throw e;
    }
    throw new TransportError(describePlatformError(e as Object, `tls dial ${target.host}`),
      platformErrorCode(e));
  }
}

function delayPromise(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, ms);
  });
}
