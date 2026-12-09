import { socket } from '@kit.NetworkKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';
import { ByteLink, PeerAddress, TransportError, tightBuffer } from './ByteLink';
import { pemDearmor } from '../identity/PEM';
import { ByteBuffer, concatBytes } from '../util/ByteBuffers';
import { describeFailure } from '../util/Errors';

type DataCallback = (chunk: Uint8Array) => void;

const PENDING_LIMIT: number = 16 * 1024 * 1024;
const MAX_TLS_RECORD_PAYLOAD: number = 16384;
const MAX_TLS_RECORD_CIPHERTEXT: number = 18432;
const MAX_HANDSHAKE_SIZE: number = 64 * 1024;

const TLS_VERSION_12_MAJOR: number = 0x03;
const TLS_VERSION_12_MINOR: number = 0x03;

const CONTENT_CHANGE_CIPHER_SPEC: number = 20;
const CONTENT_ALERT: number = 21;
const CONTENT_HANDSHAKE: number = 22;
const CONTENT_APPLICATION_DATA: number = 23;

const HS_CLIENT_HELLO: number = 1;
const HS_SERVER_HELLO: number = 2;
const HS_CERTIFICATE: number = 11;
const HS_SERVER_KEY_EXCHANGE: number = 12;
const HS_SERVER_HELLO_DONE: number = 14;
const HS_CLIENT_KEY_EXCHANGE: number = 16;
const HS_FINISHED: number = 20;

const ALERT_WARNING: number = 1;
const ALERT_FATAL: number = 2;
const ALERT_CLOSE_NOTIFY: number = 0;
const ALERT_UNEXPECTED_MESSAGE: number = 10;
const ALERT_BAD_RECORD_MAC: number = 20;
const ALERT_RECORD_OVERFLOW: number = 22;
const ALERT_HANDSHAKE_FAILURE: number = 40;
const ALERT_ILLEGAL_PARAMETER: number = 47;
const ALERT_DECODE_ERROR: number = 50;
const ALERT_DECRYPT_ERROR: number = 51;
const ALERT_INTERNAL_ERROR: number = 80;

const CIPHER_ECDHE_RSA_AES128_GCM_SHA256: number = 0xc02f;
const SCSV_EMPTY_RENEGOTIATION_INFO: number = 0x00ff;

const EXT_EC_POINT_FORMATS: number = 0x000b;
const EXT_SIGNATURE_ALGORITHMS: number = 0x000d;
const EXT_ALPN: number = 0x0010;
const EXT_EXTENDED_MASTER_SECRET: number = 0x0017;
const EXT_RENEGOTIATION_INFO: number = 0xff01;

const SIG_RSA_PKCS1_SHA256: number = 0x0401;
const SIG_RSA_PSS_RSAE_SHA256: number = 0x0804;

const NAMED_CURVE_SECP256R1: number = 0x0017;

/** SubjectPublicKeyInfo prefix for an uncompressed 65-byte P-256 EC point. */
const P256_SPKI_PREFIX: Uint8Array = new Uint8Array([
  0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01,
  0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00
]);

const LABEL_MASTER_SECRET: Uint8Array = asciiBytes('master secret');
const LABEL_EXTENDED_MASTER_SECRET: Uint8Array = asciiBytes('extended master secret');
const LABEL_KEY_EXPANSION: Uint8Array = asciiBytes('key expansion');
const LABEL_CLIENT_FINISHED: Uint8Array = asciiBytes('client finished');
const LABEL_SERVER_FINISHED: Uint8Array = asciiBytes('server finished');
const ALPN_HTTP11: Uint8Array = asciiBytes('http/1.1');

enum HandshakeState {
  WAIT_CLIENT_HELLO = 0,
  WAIT_CLIENT_KEY_EXCHANGE = 1,
  WAIT_CHANGE_CIPHER_SPEC = 2,
  WAIT_CLIENT_FINISHED = 3,
  ESTABLISHED = 4,
  CLOSED = 5
}

interface ClientHelloInfo {
  clientRandom: Uint8Array;
  sessionId: Uint8Array;
  hasEcdheRsaAes128Gcm: boolean;
  hasEmptyRenegotiationScsv: boolean;
  hasRenegotiationInfoExt: boolean;
  hasExtendedMasterSecret: boolean;
  hasEcPointFormats: boolean;
  offersHttp11Alpn: boolean;
  signatureAlgorithm: number;
}

/**
 * Parsed server certificate and private key shared across all accepted TLS connections.
 */
export class TlsServerCredentials {
  readonly certDer: Uint8Array;
  readonly priKey: cryptoFramework.PriKey;

  constructor(certDer: Uint8Array, priKey: cryptoFramework.PriKey) {
    this.certDer = certDer;
    this.priKey = priKey;
  }
}

export function createTlsServerCredentials(certPem: string, keyPem: string, keyPassword: string): TlsServerCredentials {
  const certDer: Uint8Array = pemDearmor(certPem, 'CERTIFICATE');
  const rsaGen: cryptoFramework.AsyKeyGenerator = cryptoFramework.createAsyKeyGenerator('RSA2048');
  const pair: cryptoFramework.KeyPair = keyPassword.length > 0
    ? rsaGen.convertPemKeySync(null, keyPem, keyPassword)
    : rsaGen.convertPemKeySync(null, keyPem);
  return new TlsServerCredentials(certDer, pair.priKey);
}

/**
 * Pure-ArkTS TLS 1.2 (`TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256`) server link over HarmonyOS's
 * plain `TCPSocketConnection`.
 *
 * HarmonyOS NEXT's native `TLSSocketServer` reorders decrypted 8 KiB records and stalls before
 * delivering the tail of large uploads. Running TLS 1.2 ourselves over `TCPSocketServer` using
 * `@kit.CryptoArchitectureKit` keeps the TCP byte stream in strict order while retaining native
 * AES-128-GCM, ECDHE P-256, RSA-2048, and SHA-256/HMAC acceleration.
 */
export class TlsServerLink implements ByteLink {
  private conn: socket.TCPSocketConnection;
  private peerAddress: PeerAddress;
  private creds: TlsServerCredentials;
  private log: (message: string) => void;

  private dataCallback: DataCallback | null = null;
  private closedCallback: (() => void) | null = null;
  private pending: Uint8Array[] = [];
  private pendingBytes: number = 0;

  private tcpIn: ByteBuffer = new ByteBuffer(64 * 1024);
  private hsIn: ByteBuffer = new ByteBuffer(4096);
  private transcript: Uint8Array[] = [];

  private state: HandshakeState = HandshakeState.WAIT_CLIENT_HELLO;
  private closed: boolean = false;
  private closeNotifySent: boolean = false;
  private clientEncrypted: boolean = false;
  private serverEncrypted: boolean = false;

  private clientRandom: Uint8Array = new Uint8Array(0);
  private serverRandom: Uint8Array = new Uint8Array(0);
  private useExtendedMasterSecret: boolean = false;
  private ecKeyPair: cryptoFramework.KeyPair | null = null;
  private masterSecret: Uint8Array = new Uint8Array(0);

  private clientWriteKey: cryptoFramework.SymKey | null = null;
  private serverWriteKey: cryptoFramework.SymKey | null = null;
  private clientWriteIv: Uint8Array = new Uint8Array(0);
  private serverWriteIv: Uint8Array = new Uint8Array(0);
  private readCipher: cryptoFramework.Cipher = cryptoFramework.createCipher('AES128|GCM|NoPadding');
  private writeCipher: cryptoFramework.Cipher = cryptoFramework.createCipher('AES128|GCM|NoPadding');

  private readSeqHi: number = 0;
  private readSeqLo: number = 0;
  private writeSeqHi: number = 0;
  private writeSeqLo: number = 0;

  private sendChain: Promise<void> = Promise.resolve();

  constructor(
    conn: socket.TCPSocketConnection,
    peer: PeerAddress,
    creds: TlsServerCredentials,
    log: (message: string) => void
  ) {
    this.conn = conn;
    this.peerAddress = peer;
    this.creds = creds;
    this.log = log;

    conn.on('message', (info: socket.SocketMessageInfo) => {
      this.onTcpMessage(info.message);
    });
    conn.on('close', () => {
      this.finishClose();
    });
    conn.on('error', (err: BusinessError) => {
      if (!this.closed) {
        this.log(`tls tcp socket error: ${describeFailure(err as Object)}`);
        this.finishClose();
      }
    });
  }

  peer(): PeerAddress {
    return this.peerAddress;
  }

  updatePeer(peer: PeerAddress): void {
    this.peerAddress = peer;
  }

  isTls(): boolean {
    return true;
  }

  async peerCertFingerprint(): Promise<string | null> {
    return null;
  }

  onData(callback: DataCallback): void {
    this.dataCallback = callback;
    const buffered: Uint8Array[] = this.pending;
    this.pending = [];
    this.pendingBytes = 0;
    for (let i = 0; i < buffered.length; i++) {
      callback(buffered[i]);
    }
  }

  onClosed(callback: () => void): void {
    this.closedCallback = callback;
    if (this.closed) {
      callback();
    }
  }

  async send(data: Uint8Array): Promise<void> {
    if (this.closed) {
      throw new TransportError('tls send failed: connection closed', -1);
    }
    if (data.length === 0) {
      return;
    }
    const copy: Uint8Array = new Uint8Array(data.length);
    copy.set(data);
    await this.enqueueSend((): Promise<void> => this.sendEncryptedAppData(copy));
  }

  async close(): Promise<void> {
    if (this.closed) {
      return;
    }
    if (this.serverEncrypted && !this.closeNotifySent) {
      this.closeNotifySent = true;
      try {
        await this.enqueueSend((): Promise<void> => this.sendAlertDirect(ALERT_WARNING, ALERT_CLOSE_NOTIFY));
      } catch (e) {
        // Ignore send errors while tearing down.
      }
    }
    this.closed = true;
    this.state = HandshakeState.CLOSED;
    try {
      await this.conn.close();
    } catch (e) {
      // Already closed on native side.
    }
    this.finishClose();
  }

  private enqueueSend(task: () => Promise<void>): Promise<void> {
    const next: Promise<void> = this.sendChain.then(task, task);
    this.sendChain = next.catch((): void => {
      // Keep the promise queue alive even if one write fails.
    });
    return next;
  }

  private async writeTcpRaw(bytes: Uint8Array): Promise<void> {
    try {
      const options: socket.TCPSendOptions = { data: tightBuffer(bytes) };
      await this.conn.send(options);
    } catch (e) {
      const error: BusinessError = e as BusinessError;
      throw new TransportError(`tls tcp send failed: ${error.message}`, error.code);
    }
  }

  private async sendEncryptedAppData(data: Uint8Array): Promise<void> {
    if (this.closed || !this.serverEncrypted) {
      throw new TransportError('tls send failed: connection not established', -1);
    }
    let offset: number = 0;
    while (offset < data.length) {
      const end: number = Math.min(offset + MAX_TLS_RECORD_PAYLOAD, data.length);
      const chunk: Uint8Array = data.subarray(offset, end);
      const record: Uint8Array = this.encryptRecord(CONTENT_APPLICATION_DATA, chunk);
      await this.writeTcpRaw(record);
      offset = end;
    }
  }

  private async sendAlertDirect(level: number, description: number): Promise<void> {
    const payload: Uint8Array = new Uint8Array([level & 0xff, description & 0xff]);
    const wire: Uint8Array = this.serverEncrypted
      ? this.encryptRecord(CONTENT_ALERT, payload)
      : wrapPlainRecord(CONTENT_ALERT, payload);
    await this.writeTcpRaw(wire);
  }

  private finishClose(): void {
    if (this.closed && this.state === HandshakeState.CLOSED) {
      if (this.closedCallback !== null) {
        const cb: () => void = this.closedCallback;
        this.closedCallback = null;
        cb();
      }
      return;
    }
    this.closed = true;
    this.state = HandshakeState.CLOSED;
    this.pending = [];
    this.pendingBytes = 0;
    this.transcript = [];
    this.ecKeyPair = null;
    if (this.closedCallback !== null) {
      const cb: () => void = this.closedCallback;
      this.closedCallback = null;
      cb();
    }
  }

  private failWithAlert(description: number, reason: string): void {
    if (this.closed) {
      return;
    }
    this.log(`tls server handshake/record error: ${reason}`);
    this.closed = true;
    this.state = HandshakeState.CLOSED;
    this.enqueueSend(async (): Promise<void> => {
      try {
        await this.sendAlertDirect(ALERT_FATAL, description);
      } catch (e) {
        // Best effort alert.
      }
      try {
        await this.conn.close();
      } catch (e) {
        // Ignore close errors.
      }
    });
    this.finishClose();
  }

  private onTcpMessage(message: ArrayBuffer): void {
    if (this.closed) {
      return;
    }
    const raw: Object = message as Object;
    const view: Uint8Array = raw instanceof Uint8Array ? raw as Uint8Array : new Uint8Array(message);
    if (view.length === 0) {
      return;
    }
    this.tcpIn.append(view);
    this.drainRecords();
  }

  private drainRecords(): void {
    while (!this.closed && this.tcpIn.length >= 5) {
      const contentType: number = this.tcpIn.at(0);
      const major: number = this.tcpIn.at(1);
      const minor: number = this.tcpIn.at(2);
      const fragLen: number = (this.tcpIn.at(3) << 8) | this.tcpIn.at(4);

      if (major !== 0x03 || minor < 0x00 || minor > 0x04) {
        this.failWithAlert(ALERT_DECODE_ERROR, `invalid TLS record version 0x${major.toString(16)}${minor.toString(16)}`);
        return;
      }
      if (fragLen > MAX_TLS_RECORD_CIPHERTEXT) {
        this.failWithAlert(ALERT_RECORD_OVERFLOW, `record length ${fragLen} exceeds limit`);
        return;
      }
      if (this.tcpIn.length < 5 + fragLen) {
        return;
      }
      const fragment: Uint8Array = this.tcpIn.slice(5, 5 + fragLen);
      this.tcpIn.consume(5 + fragLen);

      let plaintext: Uint8Array;
      if (this.clientEncrypted) {
        try {
          plaintext = this.decryptRecord(contentType, fragment);
        } catch (e) {
          this.failWithAlert(ALERT_BAD_RECORD_MAC, `decrypt failed (ct=${contentType}): ${describeFailure(e)}`);
          return;
        }
      } else {
        if (fragment.length > MAX_TLS_RECORD_PAYLOAD) {
          this.failWithAlert(ALERT_RECORD_OVERFLOW, `plaintext record length ${fragment.length} exceeds 16384`);
          return;
        }
        plaintext = fragment;
      }

      if (!this.handlePlaintextRecord(contentType, plaintext)) {
        return;
      }
    }
  }

  private handlePlaintextRecord(contentType: number, plaintext: Uint8Array): boolean {
    if (contentType === CONTENT_HANDSHAKE) {
      this.hsIn.append(plaintext);
      return this.drainHandshakeMessages();
    }
    if (contentType === CONTENT_CHANGE_CIPHER_SPEC) {
      if (this.hsIn.length !== 0) {
        this.failWithAlert(ALERT_UNEXPECTED_MESSAGE, 'unexpected trailing handshake bytes before ChangeCipherSpec');
        return false;
      }
      if (this.state !== HandshakeState.WAIT_CHANGE_CIPHER_SPEC || plaintext.length !== 1 || plaintext[0] !== 0x01) {
        this.failWithAlert(ALERT_UNEXPECTED_MESSAGE, `invalid ChangeCipherSpec in state ${this.state}`);
        return false;
      }
      this.clientEncrypted = true;
      this.readSeqHi = 0;
      this.readSeqLo = 0;
      this.state = HandshakeState.WAIT_CLIENT_FINISHED;
      return true;
    }
    if (contentType === CONTENT_ALERT) {
      if (plaintext.length < 2) {
        this.failWithAlert(ALERT_DECODE_ERROR, 'truncated TLS alert');
        return false;
      }
      const level: number = plaintext[0];
      const desc: number = plaintext[1];
      if (desc === ALERT_CLOSE_NOTIFY) {
        if (this.serverEncrypted && !this.closeNotifySent) {
          this.closeNotifySent = true;
          this.enqueueSend(async (): Promise<void> => {
            try {
              await this.sendAlertDirect(ALERT_WARNING, ALERT_CLOSE_NOTIFY);
            } catch (e) {
              // Ignore write error on peer close.
            }
            try {
              await this.conn.close();
            } catch (e) {
              // Ignore close error.
            }
          });
        } else {
          this.conn.close().catch((): void => {});
        }
        this.finishClose();
        return false;
      }
      if (level === ALERT_FATAL) {
        this.log(`tls peer sent fatal alert desc=${desc}`);
        this.conn.close().catch((): void => {});
        this.finishClose();
        return false;
      }
      return true;
    }
    if (contentType === CONTENT_APPLICATION_DATA) {
      if (this.state !== HandshakeState.ESTABLISHED || !this.clientEncrypted) {
        this.failWithAlert(ALERT_UNEXPECTED_MESSAGE, 'application data before handshake completion');
        return false;
      }
      if (plaintext.length > 0) {
        this.deliverAppData(plaintext);
      }
      return true;
    }
    this.failWithAlert(ALERT_UNEXPECTED_MESSAGE, `unknown TLS content type ${contentType}`);
    return false;
  }

  private deliverAppData(chunk: Uint8Array): void {
    if (this.dataCallback !== null) {
      this.dataCallback(chunk);
      return;
    }
    if (this.pendingBytes + chunk.length > PENDING_LIMIT) {
      this.failWithAlert(ALERT_INTERNAL_ERROR, 'pending plaintext buffer limit exceeded');
      return;
    }
    this.pending.push(chunk);
    this.pendingBytes += chunk.length;
  }

  private drainHandshakeMessages(): boolean {
    while (!this.closed && this.hsIn.length >= 4) {
      const msgType: number = this.hsIn.at(0);
      const bodyLen: number = (this.hsIn.at(1) << 16) | (this.hsIn.at(2) << 8) | this.hsIn.at(3);
      if (bodyLen > MAX_HANDSHAKE_SIZE) {
        this.failWithAlert(ALERT_DECODE_ERROR, `handshake message too large (${bodyLen})`);
        return false;
      }
      if (this.hsIn.length < 4 + bodyLen) {
        return true;
      }
      const rawMsg: Uint8Array = this.hsIn.slice(0, 4 + bodyLen);
      const body: Uint8Array = rawMsg.subarray(4);
      this.hsIn.consume(4 + bodyLen);

      if (!this.handleHandshakeMessage(msgType, body, rawMsg)) {
        return false;
      }
    }
    return true;
  }

  private handleHandshakeMessage(msgType: number, body: Uint8Array, rawMsg: Uint8Array): boolean {
    if (this.state === HandshakeState.WAIT_CLIENT_HELLO && msgType === HS_CLIENT_HELLO) {
      return this.onClientHello(body, rawMsg);
    }
    if (this.state === HandshakeState.WAIT_CLIENT_KEY_EXCHANGE && msgType === HS_CLIENT_KEY_EXCHANGE) {
      return this.onClientKeyExchange(body, rawMsg);
    }
    if (this.state === HandshakeState.WAIT_CLIENT_FINISHED && msgType === HS_FINISHED) {
      return this.onClientFinished(body, rawMsg);
    }
    this.failWithAlert(ALERT_UNEXPECTED_MESSAGE, `unexpected handshake message type=${msgType} in state=${this.state}`);
    return false;
  }

  private onClientHello(body: Uint8Array, rawMsg: Uint8Array): boolean {
    const hello: ClientHelloInfo | null = parseClientHello(body);
    if (hello === null) {
      this.failWithAlert(ALERT_DECODE_ERROR, 'malformed ClientHello');
      return false;
    }
    if (!hello.hasEcdheRsaAes128Gcm) {
      this.failWithAlert(ALERT_HANDSHAKE_FAILURE, 'client does not offer TLS_ECDHE_RSA_WITH_AES_128_GCM_SHA256');
      return false;
    }
    this.transcript.push(rawMsg);
    this.clientRandom = hello.clientRandom;
    this.useExtendedMasterSecret = hello.hasExtendedMasterSecret;

    // Generate 32-byte serverRandom; avoid RFC 8446 §4.1.3 TLS 1.3->1.2 downgrade sentinel.
    this.serverRandom = cryptoFramework.createRandom().generateRandomSync(32).data;
    if (this.serverRandom[24] === 0x44 && this.serverRandom[25] === 0x4f) {
      this.serverRandom[24] ^= 0x01;
    }

    const eccGen: cryptoFramework.AsyKeyGenerator = cryptoFramework.createAsyKeyGenerator('ECC256');
    const ecPair: cryptoFramework.KeyPair = eccGen.generateKeyPairSync();
    this.ecKeyPair = ecPair;
    const pubSpki: Uint8Array = ecPair.pubKey.getEncoded().data;
    if (pubSpki.length < 65 || pubSpki[pubSpki.length - 65] !== 0x04) {
      this.failWithAlert(ALERT_INTERNAL_ERROR, 'unexpected ECC256 public key SPKI layout');
      return false;
    }
    const serverEcPoint: Uint8Array = pubSpki.subarray(pubSpki.length - 65);

    const serverHelloMsg: Uint8Array = buildServerHello(this.serverRandom, hello);
    const certificateMsg: Uint8Array = buildCertificate(this.creds.certDer);
    const skeMsg: Uint8Array = buildServerKeyExchange(
      this.clientRandom,
      this.serverRandom,
      serverEcPoint,
      hello.signatureAlgorithm,
      this.creds.priKey
    );
    const shdMsg: Uint8Array = wrapHandshakeMessage(HS_SERVER_HELLO_DONE, new Uint8Array(0));

    this.transcript.push(serverHelloMsg);
    this.transcript.push(certificateMsg);
    this.transcript.push(skeMsg);
    this.transcript.push(shdMsg);

    const flight1Records: Uint8Array = concatBytes([
      wrapPlainRecord(CONTENT_HANDSHAKE, serverHelloMsg),
      wrapPlainRecord(CONTENT_HANDSHAKE, certificateMsg),
      wrapPlainRecord(CONTENT_HANDSHAKE, skeMsg),
      wrapPlainRecord(CONTENT_HANDSHAKE, shdMsg)
    ]);

    this.state = HandshakeState.WAIT_CLIENT_KEY_EXCHANGE;
    this.enqueueSend((): Promise<void> => this.writeTcpRaw(flight1Records)).catch((err: Object): void => {
      if (!this.closed) {
        this.log(`tls send ServerHello flight failed: ${describeFailure(err)}`);
        this.finishClose();
      }
    });
    return true;
  }

  private onClientKeyExchange(body: Uint8Array, rawMsg: Uint8Array): boolean {
    if (body.length < 1) {
      this.failWithAlert(ALERT_DECODE_ERROR, 'empty ClientKeyExchange');
      return false;
    }
    const pointLen: number = body[0];
    if (pointLen !== 65 || body.length !== 1 + pointLen || body[1] !== 0x04) {
      this.failWithAlert(ALERT_ILLEGAL_PARAMETER, `invalid client EC point length=${pointLen} body=${body.length}`);
      return false;
    }
    const ecPair: cryptoFramework.KeyPair | null = this.ecKeyPair;
    if (ecPair === null) {
      this.failWithAlert(ALERT_INTERNAL_ERROR, 'missing server ECDHE keypair');
      return false;
    }
    this.transcript.push(rawMsg);

    let preMasterSecret: Uint8Array;
    try {
      const clientSpki: Uint8Array = new Uint8Array(P256_SPKI_PREFIX.length + 65);
      clientSpki.set(P256_SPKI_PREFIX, 0);
      clientSpki.set(body.subarray(1, 66), P256_SPKI_PREFIX.length);
      const eccGen: cryptoFramework.AsyKeyGenerator = cryptoFramework.createAsyKeyGenerator('ECC256');
      const clientKeyPair: cryptoFramework.KeyPair = eccGen.convertKeySync({ data: clientSpki }, null);
      const agreement: cryptoFramework.KeyAgreement = cryptoFramework.createKeyAgreement('ECC256');
      preMasterSecret = agreement.generateSecretSync(ecPair.priKey, clientKeyPair.pubKey).data;
    } catch (e) {
      this.failWithAlert(ALERT_DECRYPT_ERROR, `ECDHE key agreement failed: ${describeFailure(e)}`);
      return false;
    }
    this.ecKeyPair = null;

    if (this.useExtendedMasterSecret) {
      const sessionHash: Uint8Array = sha256Concat(this.transcript);
      this.masterSecret = prfSha256(preMasterSecret, LABEL_EXTENDED_MASTER_SECRET, sessionHash, 48);
    } else {
      const randomSeed: Uint8Array = concatTwo(this.clientRandom, this.serverRandom);
      this.masterSecret = prfSha256(preMasterSecret, LABEL_MASTER_SECRET, randomSeed, 48);
    }

    const keySeed: Uint8Array = concatTwo(this.serverRandom, this.clientRandom);
    const keyBlock: Uint8Array = prfSha256(this.masterSecret, LABEL_KEY_EXPANSION, keySeed, 40);
    const aesGen: cryptoFramework.SymKeyGenerator = cryptoFramework.createSymKeyGenerator('AES128');
    this.clientWriteKey = aesGen.convertKeySync({ data: keyBlock.subarray(0, 16) });
    this.serverWriteKey = aesGen.convertKeySync({ data: keyBlock.subarray(16, 32) });
    this.clientWriteIv = sliceCopy(keyBlock, 32, 36);
    this.serverWriteIv = sliceCopy(keyBlock, 36, 40);

    this.state = HandshakeState.WAIT_CHANGE_CIPHER_SPEC;
    return true;
  }

  private onClientFinished(body: Uint8Array, rawMsg: Uint8Array): boolean {
    if (body.length !== 12) {
      this.failWithAlert(ALERT_DECODE_ERROR, `invalid Finished verify_data length=${body.length}`);
      return false;
    }
    const clientHash: Uint8Array = sha256Concat(this.transcript);
    const expectedClientVerify: Uint8Array = prfSha256(this.masterSecret, LABEL_CLIENT_FINISHED, clientHash, 12);
    if (!constantTimeEquals(body, expectedClientVerify)) {
      this.failWithAlert(ALERT_DECRYPT_ERROR, 'Client Finished verify_data mismatch');
      return false;
    }

    this.transcript.push(rawMsg);
    const serverHash: Uint8Array = sha256Concat(this.transcript);
    const serverVerify: Uint8Array = prfSha256(this.masterSecret, LABEL_SERVER_FINISHED, serverHash, 12);
    const serverFinishedMsg: Uint8Array = wrapHandshakeMessage(HS_FINISHED, serverVerify);

    this.transcript = [];
    this.masterSecret = new Uint8Array(0);

    const ccsRecord: Uint8Array = wrapPlainRecord(CONTENT_CHANGE_CIPHER_SPEC, new Uint8Array([0x01]));
    this.serverEncrypted = true;
    this.writeSeqHi = 0;
    this.writeSeqLo = 0;
    const finishedRecord: Uint8Array = this.encryptRecord(CONTENT_HANDSHAKE, serverFinishedMsg);
    const flight2: Uint8Array = concatTwo(ccsRecord, finishedRecord);

    this.state = HandshakeState.ESTABLISHED;
    this.enqueueSend((): Promise<void> => this.writeTcpRaw(flight2)).catch((err: Object): void => {
      if (!this.closed) {
        this.log(`tls send ServerFinished flight failed: ${describeFailure(err)}`);
        this.finishClose();
      }
    });
    return true;
  }

  private decryptRecord(contentType: number, fragment: Uint8Array): Uint8Array {
    if (fragment.length < 24) {
      throw new Error(`GCM record too short: ${fragment.length}`);
    }
    const key: cryptoFramework.SymKey | null = this.clientWriteKey;
    if (key === null) {
      throw new Error('missing clientWriteKey');
    }
    const explicitNonce: Uint8Array = fragment.subarray(0, 8);
    const ciphertextLen: number = fragment.length - 24;
    const ciphertext: Uint8Array = fragment.subarray(8, 8 + ciphertextLen);
    const tag: Uint8Array = fragment.subarray(8 + ciphertextLen, fragment.length);

    const nonce: Uint8Array = new Uint8Array(12);
    nonce.set(this.clientWriteIv, 0);
    nonce.set(explicitNonce, 4);

    const aad: Uint8Array = buildTls12GcmAad(this.readSeqHi, this.readSeqLo, contentType, ciphertextLen);
    const spec: cryptoFramework.GcmParamsSpec = {
      algName: 'GcmParamsSpec',
      iv: { data: nonce },
      aad: { data: aad },
      authTag: { data: tag }
    };
    this.readCipher.initSync(cryptoFramework.CryptoMode.DECRYPT_MODE, key, spec);
    const outBlob: cryptoFramework.DataBlob | null = ciphertextLen === 0
      ? this.readCipher.doFinalSync(null)
      : this.readCipher.doFinalSync({ data: ciphertext });
    this.incrementReadSeq();
    return outBlob === null ? new Uint8Array(0) : outBlob.data;
  }

  private encryptRecord(contentType: number, plaintext: Uint8Array): Uint8Array {
    const key: cryptoFramework.SymKey | null = this.serverWriteKey;
    if (key === null) {
      throw new Error('missing serverWriteKey');
    }
    const explicitNonce: Uint8Array = encodeSeq64(this.writeSeqHi, this.writeSeqLo);
    const nonce: Uint8Array = new Uint8Array(12);
    nonce.set(this.serverWriteIv, 0);
    nonce.set(explicitNonce, 4);

    const aad: Uint8Array = buildTls12GcmAad(this.writeSeqHi, this.writeSeqLo, contentType, plaintext.length);
    const spec: cryptoFramework.GcmParamsSpec = {
      algName: 'GcmParamsSpec',
      iv: { data: nonce },
      aad: { data: aad },
      authTag: { data: new Uint8Array(16) }
    };
    this.writeCipher.initSync(cryptoFramework.CryptoMode.ENCRYPT_MODE, key, spec);
    const encrypted: Uint8Array = plaintext.length === 0
      ? this.writeCipher.doFinalSync(null).data
      : this.writeCipher.doFinalSync({ data: plaintext }).data;
    this.incrementWriteSeq();

    const fragLen: number = 8 + encrypted.length;
    const record: Uint8Array = new Uint8Array(5 + fragLen);
    record[0] = contentType & 0xff;
    record[1] = TLS_VERSION_12_MAJOR;
    record[2] = TLS_VERSION_12_MINOR;
    record[3] = (fragLen >> 8) & 0xff;
    record[4] = fragLen & 0xff;
    record.set(explicitNonce, 5);
    record.set(encrypted, 13);
    return record;
  }

  private incrementReadSeq(): void {
    if (this.readSeqLo === 0xffffffff) {
      this.readSeqLo = 0;
      this.readSeqHi = (this.readSeqHi + 1) >>> 0;
      return;
    }
    this.readSeqLo = (this.readSeqLo + 1) >>> 0;
  }

  private incrementWriteSeq(): void {
    if (this.writeSeqLo === 0xffffffff) {
      this.writeSeqLo = 0;
      this.writeSeqHi = (this.writeSeqHi + 1) >>> 0;
      return;
    }
    this.writeSeqLo = (this.writeSeqLo + 1) >>> 0;
  }
}

// ---------------------------------------------------------------------------
// TLS 1.2 Wire Parsers & Builders
// ---------------------------------------------------------------------------

function parseClientHello(body: Uint8Array): ClientHelloInfo | null {
  if (body.length < 38) {
    return null;
  }
  const clientRandom: Uint8Array = sliceCopy(body, 2, 34);
  let pos: number = 34;

  const sessionIdLen: number = body[pos++];
  if (pos + sessionIdLen + 2 > body.length) {
    return null;
  }
  const sessionId: Uint8Array = sliceCopy(body, pos, pos + sessionIdLen);
  pos += sessionIdLen;

  const cipherSuitesLen: number = (body[pos] << 8) | body[pos + 1];
  pos += 2;
  if ((cipherSuitesLen & 1) !== 0 || pos + cipherSuitesLen + 1 > body.length) {
    return null;
  }
  let hasEcdheRsaAes128Gcm: boolean = false;
  let hasEmptyRenegotiationScsv: boolean = false;
  for (let i = 0; i < cipherSuitesLen; i += 2) {
    const suite: number = (body[pos + i] << 8) | body[pos + i + 1];
    if (suite === CIPHER_ECDHE_RSA_AES128_GCM_SHA256) {
      hasEcdheRsaAes128Gcm = true;
    } else if (suite === SCSV_EMPTY_RENEGOTIATION_INFO) {
      hasEmptyRenegotiationScsv = true;
    }
  }
  pos += cipherSuitesLen;

  const compLen: number = body[pos++];
  if (compLen < 1 || pos + compLen > body.length) {
    return null;
  }
  pos += compLen;

  let hasRenegotiationInfoExt: boolean = false;
  let hasExtendedMasterSecret: boolean = false;
  let hasEcPointFormats: boolean = false;
  let offersHttp11Alpn: boolean = false;
  let signatureAlgorithm: number = SIG_RSA_PKCS1_SHA256;

  if (pos < body.length) {
    if (pos + 2 > body.length) {
      return null;
    }
    const extTotalLen: number = (body[pos] << 8) | body[pos + 1];
    pos += 2;
    if (pos + extTotalLen !== body.length) {
      return null;
    }
    const extEnd: number = pos + extTotalLen;
    while (pos < extEnd) {
      if (pos + 4 > extEnd) {
        return null;
      }
      const extType: number = (body[pos] << 8) | body[pos + 1];
      const extLen: number = (body[pos + 2] << 8) | body[pos + 3];
      pos += 4;
      if (pos + extLen > extEnd) {
        return null;
      }
      const extData: Uint8Array = body.subarray(pos, pos + extLen);
      pos += extLen;

      if (extType === EXT_RENEGOTIATION_INFO) {
        hasRenegotiationInfoExt = true;
      } else if (extType === EXT_EXTENDED_MASTER_SECRET) {
        hasExtendedMasterSecret = true;
      } else if (extType === EXT_EC_POINT_FORMATS) {
        hasEcPointFormats = true;
      } else if (extType === EXT_ALPN) {
        offersHttp11Alpn = alpnOffersHttp11(extData);
      } else if (extType === EXT_SIGNATURE_ALGORITHMS) {
        signatureAlgorithm = chooseRsaSha256SignatureAlg(extData);
      }
    }
  }

  return {
    clientRandom: clientRandom,
    sessionId: sessionId,
    hasEcdheRsaAes128Gcm: hasEcdheRsaAes128Gcm,
    hasEmptyRenegotiationScsv: hasEmptyRenegotiationScsv,
    hasRenegotiationInfoExt: hasRenegotiationInfoExt,
    hasExtendedMasterSecret: hasExtendedMasterSecret,
    hasEcPointFormats: hasEcPointFormats,
    offersHttp11Alpn: offersHttp11Alpn,
    signatureAlgorithm: signatureAlgorithm
  };
}

function alpnOffersHttp11(extData: Uint8Array): boolean {
  if (extData.length < 2) {
    return false;
  }
  const listLen: number = (extData[0] << 8) | extData[1];
  if (2 + listLen > extData.length) {
    return false;
  }
  let pos: number = 2;
  const end: number = 2 + listLen;
  while (pos < end) {
    const protoLen: number = extData[pos++];
    if (pos + protoLen > end) {
      return false;
    }
    if (protoLen === ALPN_HTTP11.length) {
      let match: boolean = true;
      for (let i = 0; i < protoLen; i++) {
        if (extData[pos + i] !== ALPN_HTTP11[i]) {
          match = false;
          break;
        }
      }
      if (match) {
        return true;
      }
    }
    pos += protoLen;
  }
  return false;
}

function chooseRsaSha256SignatureAlg(extData: Uint8Array): number {
  if (extData.length < 2) {
    return SIG_RSA_PKCS1_SHA256;
  }
  const listLen: number = (extData[0] << 8) | extData[1];
  if ((listLen & 1) !== 0 || 2 + listLen > extData.length) {
    return SIG_RSA_PKCS1_SHA256;
  }
  let hasPkcs1: boolean = false;
  let hasPss: boolean = false;
  for (let i = 0; i < listLen; i += 2) {
    const alg: number = (extData[2 + i] << 8) | extData[2 + i + 1];
    if (alg === SIG_RSA_PKCS1_SHA256) {
      hasPkcs1 = true;
    } else if (alg === SIG_RSA_PSS_RSAE_SHA256) {
      hasPss = true;
    }
  }
  if (hasPkcs1) {
    return SIG_RSA_PKCS1_SHA256;
  }
  if (hasPss) {
    return SIG_RSA_PSS_RSAE_SHA256;
  }
  return SIG_RSA_PKCS1_SHA256;
}

function buildServerHello(serverRandom: Uint8Array, hello: ClientHelloInfo): Uint8Array {
  const extensions: Uint8Array[] = [];
  if (hello.hasRenegotiationInfoExt || hello.hasEmptyRenegotiationScsv) {
    extensions.push(buildExtension(EXT_RENEGOTIATION_INFO, new Uint8Array([0x00])));
  }
  if (hello.hasExtendedMasterSecret) {
    extensions.push(buildExtension(EXT_EXTENDED_MASTER_SECRET, new Uint8Array(0)));
  }
  if (hello.hasEcPointFormats) {
    extensions.push(buildExtension(EXT_EC_POINT_FORMATS, new Uint8Array([0x01, 0x00])));
  }
  if (hello.offersHttp11Alpn) {
    const alpnBody: Uint8Array = new Uint8Array(3 + ALPN_HTTP11.length);
    const listLen: number = 1 + ALPN_HTTP11.length;
    alpnBody[0] = (listLen >> 8) & 0xff;
    alpnBody[1] = listLen & 0xff;
    alpnBody[2] = ALPN_HTTP11.length & 0xff;
    alpnBody.set(ALPN_HTTP11, 3);
    extensions.push(buildExtension(EXT_ALPN, alpnBody));
  }

  const extBytes: Uint8Array = concatBytes(extensions);
  // Echo empty sessionId (fresh handshake per connection, no session resumption).
  const fixedLen: number = 2 + 32 + 1 + 2 + 1;
  const totalLen: number = fixedLen + (extBytes.length > 0 ? 2 + extBytes.length : 0);
  const body: Uint8Array = new Uint8Array(totalLen);
  let pos: number = 0;
  body[pos++] = TLS_VERSION_12_MAJOR;
  body[pos++] = TLS_VERSION_12_MINOR;
  body.set(serverRandom, pos);
  pos += 32;
  body[pos++] = 0; // session_id length = 0
  body[pos++] = (CIPHER_ECDHE_RSA_AES128_GCM_SHA256 >> 8) & 0xff;
  body[pos++] = CIPHER_ECDHE_RSA_AES128_GCM_SHA256 & 0xff;
  body[pos++] = 0; // compression_method = null
  if (extBytes.length > 0) {
    body[pos++] = (extBytes.length >> 8) & 0xff;
    body[pos++] = extBytes.length & 0xff;
    body.set(extBytes, pos);
  }
  return wrapHandshakeMessage(HS_SERVER_HELLO, body);
}

function buildExtension(extType: number, data: Uint8Array): Uint8Array {
  const out: Uint8Array = new Uint8Array(4 + data.length);
  out[0] = (extType >> 8) & 0xff;
  out[1] = extType & 0xff;
  out[2] = (data.length >> 8) & 0xff;
  out[3] = data.length & 0xff;
  out.set(data, 4);
  return out;
}

function buildCertificate(certDer: Uint8Array): Uint8Array {
  const listLen: number = 3 + certDer.length;
  const body: Uint8Array = new Uint8Array(3 + listLen);
  body[0] = (listLen >> 16) & 0xff;
  body[1] = (listLen >> 8) & 0xff;
  body[2] = listLen & 0xff;
  body[3] = (certDer.length >> 16) & 0xff;
  body[4] = (certDer.length >> 8) & 0xff;
  body[5] = certDer.length & 0xff;
  body.set(certDer, 6);
  return wrapHandshakeMessage(HS_CERTIFICATE, body);
}

function buildServerKeyExchange(
  clientRandom: Uint8Array,
  serverRandom: Uint8Array,
  serverEcPoint: Uint8Array,
  sigAlg: number,
  priKey: cryptoFramework.PriKey
): Uint8Array {
  const params: Uint8Array = new Uint8Array(4 + serverEcPoint.length);
  params[0] = 0x03; // named_curve
  params[1] = (NAMED_CURVE_SECP256R1 >> 8) & 0xff;
  params[2] = NAMED_CURVE_SECP256R1 & 0xff;
  params[3] = serverEcPoint.length & 0xff;
  params.set(serverEcPoint, 4);

  const signedInput: Uint8Array = concatBytes([clientRandom, serverRandom, params]);
  let signer: cryptoFramework.Sign;
  if (sigAlg === SIG_RSA_PSS_RSAE_SHA256) {
    signer = cryptoFramework.createSign('RSA2048|PSS|SHA256|MGF1_SHA256');
    signer.setSignSpec(cryptoFramework.SignSpecItem.PSS_SALT_LEN_NUM, 32);
  } else {
    signer = cryptoFramework.createSign('RSA2048|PKCS1|SHA256');
  }
  signer.initSync(priKey);
  const signature: Uint8Array = signer.signSync({ data: signedInput }).data;

  const body: Uint8Array = new Uint8Array(params.length + 4 + signature.length);
  body.set(params, 0);
  let pos: number = params.length;
  body[pos++] = (sigAlg >> 8) & 0xff;
  body[pos++] = sigAlg & 0xff;
  body[pos++] = (signature.length >> 8) & 0xff;
  body[pos++] = signature.length & 0xff;
  body.set(signature, pos);
  return wrapHandshakeMessage(HS_SERVER_KEY_EXCHANGE, body);
}

function wrapHandshakeMessage(msgType: number, body: Uint8Array): Uint8Array {
  const out: Uint8Array = new Uint8Array(4 + body.length);
  out[0] = msgType & 0xff;
  out[1] = (body.length >> 16) & 0xff;
  out[2] = (body.length >> 8) & 0xff;
  out[3] = body.length & 0xff;
  out.set(body, 4);
  return out;
}

function wrapPlainRecord(contentType: number, fragment: Uint8Array): Uint8Array {
  const out: Uint8Array = new Uint8Array(5 + fragment.length);
  out[0] = contentType & 0xff;
  out[1] = TLS_VERSION_12_MAJOR;
  out[2] = TLS_VERSION_12_MINOR;
  out[3] = (fragment.length >> 8) & 0xff;
  out[4] = fragment.length & 0xff;
  out.set(fragment, 5);
  return out;
}

// ---------------------------------------------------------------------------
// Crypto & PRF Helpers (TLS 1.2 P_SHA256 + SHA-256)
// ---------------------------------------------------------------------------

function sha256Concat(chunks: Uint8Array[]): Uint8Array {
  const md: cryptoFramework.Md = cryptoFramework.createMd('SHA256');
  for (let i = 0; i < chunks.length; i++) {
    if (chunks[i].length > 0) {
      md.updateSync({ data: chunks[i] });
    }
  }
  return md.digestSync().data;
}

function prfSha256(secret: Uint8Array, label: Uint8Array, seed: Uint8Array, outLen: number): Uint8Array {
  const labelAndSeed: Uint8Array = concatTwo(label, seed);
  const hmacGen: cryptoFramework.SymKeyGenerator = cryptoFramework.createSymKeyGenerator('HMAC');
  const hmacKey: cryptoFramework.SymKey = hmacGen.convertKeySync({ data: secret });

  const out: Uint8Array = new Uint8Array(outLen);
  let produced: number = 0;
  let a: Uint8Array = labelAndSeed;

  while (produced < outLen) {
    a = hmacSha256(hmacKey, a);
    const p: Uint8Array = hmacSha256(hmacKey, concatTwo(a, labelAndSeed));
    const take: number = Math.min(p.length, outLen - produced);
    out.set(p.subarray(0, take), produced);
    produced += take;
  }
  return out;
}

function hmacSha256(key: cryptoFramework.SymKey, data: Uint8Array): Uint8Array {
  const mac: cryptoFramework.Mac = cryptoFramework.createMac('SHA256');
  mac.initSync(key);
  if (data.length > 0) {
    mac.updateSync({ data: data });
  }
  return mac.doFinalSync().data;
}

function buildTls12GcmAad(seqHi: number, seqLo: number, contentType: number, plainLen: number): Uint8Array {
  const aad: Uint8Array = new Uint8Array(13);
  writeUint32BE(aad, 0, seqHi);
  writeUint32BE(aad, 4, seqLo);
  aad[8] = contentType & 0xff;
  aad[9] = TLS_VERSION_12_MAJOR;
  aad[10] = TLS_VERSION_12_MINOR;
  aad[11] = (plainLen >> 8) & 0xff;
  aad[12] = plainLen & 0xff;
  return aad;
}

function encodeSeq64(hi: number, lo: number): Uint8Array {
  const out: Uint8Array = new Uint8Array(8);
  writeUint32BE(out, 0, hi);
  writeUint32BE(out, 4, lo);
  return out;
}

function writeUint32BE(buf: Uint8Array, offset: number, val: number): void {
  buf[offset] = (val >>> 24) & 0xff;
  buf[offset + 1] = (val >>> 16) & 0xff;
  buf[offset + 2] = (val >>> 8) & 0xff;
  buf[offset + 3] = val & 0xff;
}

function concatTwo(a: Uint8Array, b: Uint8Array): Uint8Array {
  const out: Uint8Array = new Uint8Array(a.length + b.length);
  out.set(a, 0);
  out.set(b, a.length);
  return out;
}

function sliceCopy(src: Uint8Array, start: number, end: number): Uint8Array {
  const out: Uint8Array = new Uint8Array(end - start);
  out.set(src.subarray(start, end), 0);
  return out;
}

function constantTimeEquals(a: Uint8Array, b: Uint8Array): boolean {
  if (a.length !== b.length) {
    return false;
  }
  let diff: number = 0;
  for (let i = 0; i < a.length; i++) {
    diff |= a[i] ^ b[i];
  }
  return diff === 0;
}

function asciiBytes(text: string): Uint8Array {
  const out: Uint8Array = new Uint8Array(text.length);
  for (let i = 0; i < text.length; i++) {
    out[i] = text.charCodeAt(i) & 0xff;
  }
  return out;
}
