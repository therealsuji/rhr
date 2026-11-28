// rhr relay on Cloudflare Workers.
//
// ONE Durable Object for every session. It holds two WebSockets per session —
// the device bridge (dials out from the phone) and the host CLI — and forwards
// text control messages between them, keyed by session code.
//
// A Durable Object earns its place here for exactly one reason: a phone
// waiting for the user's computer holds an idle socket for hours, and a plain Worker
// cannot hold a socket at all. Hibernation makes that wait free; polling
// instead would cost millions of requests a day once there are more than a
// handful of phones. Everything else the relay does is a few kilobytes of
// signaling.
//
// That reason does not scale with sessions, so neither does the object count.
// A single instance handles tens of thousands of concurrent sockets, far more
// than this will see; if it ever stops being enough, hashing the code across a
// fixed handful of shards is a one-line change. Binary tunnel payloads are
// rejected: they belong on the direct WebRTC data channel.
//
// Routes:
//   GET /s/<code>/device  — device bridge end
//   GET /s/<code>/host    — host CLI end
//   GET /healthz
//
// <code> is either a typed session code (its own credential) or a device's
// account rendezvous, `dev-<installationId>`, which needs a ticket from the
// host and the installation secret from the phone.
//
// The relay never parses tunnel frames. The one exception: the most recent
// TEXT frame from the device (the bridge's "info" hello carrying the VM
// service URI) is cached and replayed to a host that connects later, so
// connection order doesn't matter. The cache lives in DO storage (hibernation
// wipes in-memory state) and is cleared when the device disconnects — a dead
// device's info would tunnel the host into nothing.
//
// Every accepted socket carries a generation: the count of sockets accepted
// for its role so far. A replaced socket keeps running until its close event
// arrives, which can be long after its replacement is live, so anything that
// mutates shared session state first checks that the socket is still the
// current one for its role. Without that check a predecessor's close event
// tears down its own successor.

import {
	type AccountsEnv,
	accountForToken,
	accountsForInstallation,
	cleanLabel,
	createInvite,
	devicesForAccount,
	endMembership,
	hasMembership,
	installationIsGenuine,
	installationOf,
	inviteAccount,
	mintTicket,
	redeemInvite,
	refreshAccountEmail,
	rendezvousFor,
	ticketOpens,
} from "./accounts";
import { connectionPage } from "./connect-page";
import { decodeBase64Url } from "./verify_token";

export interface Env extends AccountsEnv {
	SESSIONS: DurableObjectNamespace;
	/** Session socket opens, per client address. */
	CONNECT_LIMIT: RateLimit;
	/** Account and device HTTP calls, per client address. */
	ACCOUNT_LIMIT: RateLimit;
	/**
	 * Optional external binary-WS relay origin (e.g. a dedicated VPS running
	 * `relay/bin/relay.dart` with `RHR_ALLOW_BINARY_PAYLOADS=1`). When unset,
	 * fallback sessions land on a dedicated Durable Object shard on this Worker.
	 */
	FALLBACK_RELAY_URL?: string;
	/** Number of dedicated fallback DO shards (defaults to 1). */
	FALLBACK_SHARDS?: string;
	/** Optional HMAC key for fallback tokens; defaults to TICKET_KEY. */
	FALLBACK_KEY?: string;
}

// This deployment's own WorkOS environment. The /login redirect forwards only
// here, because authkit.app is shared across every WorkOS tenant.
const AUTHKIT_HOST = "bright-dandelion-45.authkit.app";

type Role = "device" | "host";

// The tunnel grants VM-service access (arbitrary code execution in the app),
// so the session code is a bearer token. Only the shape the CLI mints is
// accepted: anything shorter or hand-picked is guessable. Mirrors
// bridge/lib/session_code.dart.
const SESSION_CODE =
	/^rhr-[2-9a-hjkmnp-z]{4}-[2-9a-hjkmnp-z]{4}-[2-9a-hjkmnp-z]{4}$/;

/** Header carrying a host's rendezvous ticket from /account/connect. */
const TICKET_HEADER = "x-rhr-ticket";

/** Header carrying a phone's installation secret, on its rendezvous only. */
const SECRET_HEADER = "x-rhr-installation-secret";

/** The single relay object's name. Every signaling session shares it. */
const RELAY_OBJECT = "relay";
/** Dedicated Durable Object prefix for binary fallback sessions, separate from signaling. */
const FALLBACK_OBJECT_PREFIX = "fallback-";
/** How long a minted fallback token remains valid to open its sockets. */
const FALLBACK_TOKEN_TTL_MS = 5 * 60 * 1000;
/** Largest binary frame accepted on a fallback socket (tunnel reads are ≤ 64 KiB). */
const MAX_FALLBACK_BINARY_BYTES = 1024 * 1024;
/** Shape of an unsigned local-dev fallback token (when no HMAC key is configured). */
const UNSIGNED_FALLBACK_TOKEN = /^fb-[A-Za-z0-9_-]{22}$/;
// A cached device info older than this is assumed stale (the device socket
// died without a close event, e.g. eviction).
const INFO_TTL_MS = 24 * 60 * 60 * 1000;
const MAX_CONTROL_MESSAGE_BYTES = 64 * 1024;
const textEncoder = new TextEncoder();

const base64Url = (bytes: Uint8Array) =>
	btoa(String.fromCharCode(...bytes))
		.replaceAll("+", "-")
		.replaceAll("/", "_")
		.replaceAll("=", "");

const fallbackHmacKey = (secret: string) =>
	crypto.subtle.importKey(
		"raw",
		textEncoder.encode(secret),
		{ name: "HMAC", hash: "SHA-256" },
		false,
		["sign", "verify"],
	);

const fallbackSecretOf = (env: Env): string | null =>
	env.FALLBACK_KEY || env.TICKET_KEY || null;

/**
 * Mints a short-lived bearer token for a single binary fallback pair.
 * Signed with HMAC-SHA256 when a secret is configured so strangers cannot
 * open arbitrary `/f/` channels without first being admitted on `/s/`.
 */
async function mintFallbackToken(env: Env): Promise<string> {
	const id = base64Url(crypto.getRandomValues(new Uint8Array(16)));
	const secret = fallbackSecretOf(env);
	if (!secret) return `fb-${id}`;
	const payload = base64Url(
		textEncoder.encode(
			JSON.stringify({
				s: id,
				e: Date.now() + FALLBACK_TOKEN_TTL_MS,
			}),
		),
	);
	const signature = await crypto.subtle.sign(
		"HMAC",
		await fallbackHmacKey(secret),
		textEncoder.encode(payload),
	);
	return `fb-${payload}.${base64Url(new Uint8Array(signature))}`;
}

/** Verifies a `/f/<token>` token before routing to a fallback DO shard. */
async function verifyFallbackToken(env: Env, token: string): Promise<boolean> {
	const secret = fallbackSecretOf(env);
	if (!secret) return UNSIGNED_FALLBACK_TOKEN.test(token);
	if (!token.startsWith("fb-")) return false;
	const body = token.slice(3);
	const [payload, signaturePart, ...rest] = body.split(".");
	if (!payload || !signaturePart || rest.length > 0) return false;
	const signature = decodeBase64Url(signaturePart);
	if (!signature) return false;
	const valid = await crypto.subtle.verify(
		"HMAC",
		await fallbackHmacKey(secret),
		signature as BufferSource,
		textEncoder.encode(payload) as BufferSource,
	);
	if (!valid) return false;
	const bytes = decodeBase64Url(payload);
	if (!bytes) return false;
	try {
		const claims = JSON.parse(new TextDecoder().decode(bytes)) as {
			s?: unknown;
			e?: unknown;
		};
		return (
			typeof claims.s === "string" &&
			typeof claims.e === "number" &&
			Date.now() < claims.e
		);
	} catch {
		return false;
	}
}

/** Deterministic shard name for a fallback token across `FALLBACK_SHARDS`. */
function fallbackShardName(env: Env, token: string): string {
	const parsed = Number.parseInt(env.FALLBACK_SHARDS ?? "1", 10);
	const shards = Number.isFinite(parsed) && parsed > 0 ? parsed : 1;
	if (shards === 1) return `${FALLBACK_OBJECT_PREFIX}0`;
	let hash = 2166136261;
	for (let i = 0; i < token.length; i++) {
		hash ^= token.charCodeAt(i);
		hash = Math.imul(hash, 16777619);
	}
	return `${FALLBACK_OBJECT_PREFIX}${(hash >>> 0) % shards}`;
}

// Per-connection diagnostics, keyed off the socket via a serialized tag so it
// survives hibernation restarts. Lets us attribute a drop to a close code /
// wall-clock rather than guessing at "free tier limits".
interface ConnMeta {
	role: Role;
	connectedAt: number;
	msgs: number;
	bytes: number;
	/**
	 * Which socket this is for its role, counting from 1. Immutable: tags are
	 * fixed at acceptWebSocket, which is what makes this a reliable identity
	 * for a socket that may outlive its own replacement.
	 */
	generation: number;
}

/** When a socket's peer was last heard from, kept with the socket. */
interface Heard {
	lastSeen: number;
}

// Every key and socket tag carries the session code, because one object now
// holds every session: without it, one session's state would answer for
// another's.
const generationKey = (code: string, role: Role) => `gen:${code}:${role}`;
const claimKey = (code: string) => `claim:${code}`;
const pausedKey = (code: string) => `paused:${code}`;
const infoKey = (code: string) => `info:${code}`;
const infoAtKey = (code: string) => `infoAt:${code}`;
const infoGenKey = (code: string) => `infoGen:${code}`;

/** Socket tag identifying which session and role a connection belongs to. */
const socketTag = (code: string, role: Role) => `${code}|${role}`;

// How long a host's claim on a phone outlives its socket. Long enough that the
// CLI's own recovery loop (which backs off for seconds) reconnects into the
// claim it already held, short enough that a laptop that crashed or walked out
// of the building gives the phone back without anyone intervening.
//
// A claim is only consulted while it is unexpired AND its holder is absent: a
// live socket holds the phone on its own, so these seconds only matter across
// a disconnect.
const CLAIM_GRACE_MS = 45_000;

// How long a host may say nothing before its socket counts as gone. Hosts
// send an app-level ping every 20 s; one that was killed outright leaves a
// socket Cloudflare can take many minutes to close (observed: 14), which held
// the phone against every other host for all of that time.
const HOST_SILENT_MS = 60_000;

/**
 * Who currently holds the device, across disconnects.
 *
 * Without this a second host's connect silently evicts the first, which on a
 * phone driven from several terminals or agents means whoever typed most
 * recently wins and the session already on the screen is cut off.
 */
interface Claim {
	/** Opaque per-invocation id: identity for resuming across a reconnect. */
	claimId: string;
	generation: number;
	/** When the grace period ends. Only meaningful while the holder is away. */
	expiresAt: number;
}

/**
 * Set while the user has paused the phone.
 *
 * Stopping a session without this just hands the phone to whoever asks next,
 * which reads as the Stop button not working: the user ends a session on the
 * phone, the host's recovery loop reclaims it a second later, and the screen
 * is taken over again. Pause is what actually gives the phone back.
 */

/**
 * A host announces the claim it is resuming with this header. The granted claim
 * comes back as a control frame instead: neither Dart WebSocket client exposes
 * the upgrade response, and a frame rides the channel that already exists.
 */
const CLAIM_HEADER = "x-rhr-claim";

export class RelaySession implements DurableObject {
	constructor(
		private ctx: DurableObjectState,
		private env: Env,
	) {}

	async fetch(request: Request): Promise<Response> {
		const url = new URL(request.url);
		// Session code or fallback token = the path segment before the role.
		// /s/<code>/<role>  or  /f/<token>/<role>
		const parts = url.pathname.split("/").filter(Boolean);
		const kind = parts[0];
		const role = parts.at(-1) as Role;
		const code = parts.at(-2) as string;

		if (request.headers.get("Upgrade") !== "websocket") {
			console.log(`[rhr] ${role} NON-WS request → 426`);
			return new Response("expected websocket", { status: 426 });
		}

		if (kind === "f") {
			return this.acceptFallback(code, role);
		}

		const before = {
			host: this.ctx.getWebSockets(socketTag(code, "host")).length,
			device: this.ctx.getWebSockets(socketTag(code, "device")).length,
		};

		// A host asks to hold the phone; a device reconnecting is the same phone
		// coming back, so it keeps the old replace-on-connect behaviour.
		let claim: Claim | null = null;
		if (role === "host") {
			const decision = await this.admitHost(
				code,
				request.headers.get(CLAIM_HEADER),
				this.liveHosts(code).length > 0,
			);
			if (decision.refused) {
				console.log(`[rhr] host REFUSED ${decision.reason}`);
				// A status rather than a close code: the CLI learns why before it
				// has a socket to be closed on, so it can stop instead of retrying
				// into a fight for the phone. The status carries the reason,
				// because dart:io drops the body: 409 busy, 423 paused.
				return new Response(decision.reason, {
					status: decision.status,
					headers: { "content-type": "text/plain" },
				});
			}
			claim = decision.claim;
		}

		// One connection per role: kick the previous holder. The evicted socket
		// stays alive until its own close event arrives, so it must not be able
		// to act on the session from here on — hence the generation.
		for (const ws of this.ctx.getWebSockets(socketTag(code, role))) {
			ws.close(1000, "replaced by new connection");
		}

		const generation =
			((await this.ctx.storage.get<number>(generationKey(code, role))) ?? 0) +
			1;
		await this.ctx.storage.put(generationKey(code, role), generation);
		if (claim) {
			await this.ctx.storage.put(claimKey(code), { ...claim, generation });
		}

		const pair = new WebSocketPair();
		const meta: ConnMeta = {
			role,
			connectedAt: Date.now(),
			msgs: 0,
			bytes: 0,
			generation,
		};
		this.ctx.acceptWebSocket(pair[1], [
			socketTag(code, role),
			JSON.stringify(meta),
		]);
		pair[1].serializeAttachment({ lastSeen: Date.now() } satisfies Heard);
		console.log(
			`[rhr] ${role} CONNECTED gen=${generation} ` +
				`(was host=${before.host} device=${before.device})`,
		);
		if (role === "host") {
			const deviceLive =
				this.ctx.getWebSockets(socketTag(code, "device")).length > 0;
			const info = await this.ctx.storage.get<string>(infoKey(code));
			const at = (await this.ctx.storage.get<number>(infoAtKey(code))) ?? 0;
			const infoGen =
				(await this.ctx.storage.get<number>(infoGenKey(code))) ?? 0;
			const deviceGen =
				(await this.ctx.storage.get<number>(generationKey(code, "device"))) ??
				0;
			const fresh = info !== undefined && Date.now() - at < INFO_TTL_MS;
			// Info from a device connection that has since been replaced describes
			// a VM the current device is not serving; replaying it would tunnel
			// the host into nothing.
			const current = infoGen === deviceGen;
			console.log(
				`[rhr] host replay check: deviceLive=${deviceLive} ` +
					`hasInfo=${info !== undefined} fresh=${fresh} ` +
					`infoGen=${infoGen} deviceGen=${deviceGen}`,
			);
			if (deviceLive && fresh && current) {
				pair[1].send(info);
				console.log("[rhr] host replayed cached info");
			}
		}
		if (claim) {
			// The host needs its claim id to resume this same claim after a drop
			// rather than arrive as a stranger and be told the phone is busy.
			pair[1].send(JSON.stringify({ t: "claim", id: claim.claimId }));
		}
		return new Response(null, { status: 101, webSocket: pair[0] });
	}

	/**
	 * Decides whether a connecting host may hold this phone.
	 *
	 * Three cases, in order:
	 *
	 *   - Nobody holds it, or the last holder's grace ran out: admit, new claim.
	 *   - The caller names the claim that is still standing: admit, same claim.
	 *     This is the CLI's own recovery loop coming back after a drop, which is
	 *     routine, so it must resume rather than be told its own phone is busy.
	 *   - Anyone else while the holder is live or still inside its grace: refuse.
	 *
	 * `holderLive` decides whether the grace period even applies: a connected
	 * holder owns the phone outright, and the clock only matters once it is
	 * gone.
	 */
	private async admitHost(
		code: string,
		offeredClaimId: string | null,
		holderLive: boolean,
	): Promise<
		| { refused: false; claim: Claim }
		| { refused: true; status: 409 | 423; reason: string }
	> {
		if (await this.ctx.storage.get<boolean>(pausedKey(code))) {
			return {
				refused: true,
				status: 423,
				reason: "paused: this device was paused on the phone",
			};
		}
		const held = await this.ctx.storage.get<Claim>(claimKey(code));
		const now = Date.now();

		if (held && offeredClaimId === held.claimId) {
			return {
				refused: false,
				claim: { ...held, expiresAt: now + CLAIM_GRACE_MS },
			};
		}
		if (held && (holderLive || now < held.expiresAt)) {
			const seconds = Math.max(0, Math.round((held.expiresAt - now) / 1000));
			return {
				refused: true,
				status: 409,
				reason: holderLive
					? "busy: another host is connected to this device"
					: `busy: another host holds this device for ${seconds}s more`,
			};
		}
		return {
			refused: false,
			claim: {
				claimId: crypto.randomUUID(),
				generation: 0,
				expiresAt: now + CLAIM_GRACE_MS,
			},
		};
	}

	/**
	 * Accepts one end of a dedicated binary-WS fallback pair (`/f/<token>/<role>`).
	 *
	 * Lives on its own DO shard (`fallback-N`), writes nothing to DO storage, and
	 * signals `{"t":"ready"}` to both peers once both ends are attached so no
	 * binary frame can race the other peer's handshake.
	 */
	private acceptFallback(token: string, role: Role): Response {
		const tag = `f:${token}|${role}`;
		for (const ws of this.ctx.getWebSockets(tag)) {
			ws.close(1000, "replaced by new connection");
		}
		const pair = new WebSocketPair();
		const meta: ConnMeta = {
			role,
			connectedAt: Date.now(),
			msgs: 0,
			bytes: 0,
			generation: 1,
		};
		this.ctx.acceptWebSocket(pair[1], [tag, JSON.stringify(meta)]);
		const peer: Role = role === "device" ? "host" : "device";
		const peers = this.ctx.getWebSockets(`f:${token}|${peer}`);
		if (peers.length > 0) {
			const ready = JSON.stringify({ t: "ready" });
			try {
				pair[1].send(ready);
			} catch {
				// Closed before ready.
			}
			for (const other of peers) {
				try {
					other.send(ready);
				} catch {
					// Peer already gone.
				}
			}
		}
		console.log(`[rhr] fallback ${role} CONNECTED peers=${peers.length}`);
		return new Response(null, { status: 101, webSocket: pair[0] });
	}

	async webSocketMessage(ws: WebSocket, message: string | ArrayBuffer) {
		const { kind, code, role } = this.socketIdentity(ws);
		if (kind === "f") {
			this.handleFallbackMessage(ws, code, role, message);
			return;
		}
		if (typeof message !== "string") {
			console.warn(
				`[rhr] ${role} rejected binary payload (${message.byteLength} bytes)`,
			);
			ws.close(4002, "binary payload disabled");
			return;
		}
		const messageBytes = textEncoder.encode(message).byteLength;
		if (messageBytes > MAX_CONTROL_MESSAGE_BYTES) {
			console.warn(
				`[rhr] ${role} rejected oversized control message (${messageBytes} bytes)`,
			);
			ws.close(4003, "control message too large");
			return;
		}
		const meta = this.metaOf(ws);
		if (meta) {
			meta.msgs++;
			meta.bytes += messageBytes;
		}
		if (role === "host") {
			ws.serializeAttachment({ lastSeen: Date.now() } satisfies Heard);
		}
		// The message's type, read from its `t` field. A substring match
		// would let any payload that merely mentions "pause" pause the phone.
		const type = messageType(message);
		// Pause and resume, which only the phone may set: it is the one that
		// knows whether the user is holding it.
		if (role === "device" && type === "pause") {
			await this.ctx.storage.put(pausedKey(code), true);
			await this.ctx.storage.delete(claimKey(code));
			// 1001 (going away) rather than a custom code: the runtime accepts it
			// on a hibernatable socket, and the CLI already treats it as a clean
			// end of session rather than an error to retry through.
			this.closeRole(code, "host", 1001, "paused on the phone");
			console.log("[rhr] device paused on the phone");
			return;
		}
		if (role === "device" && type === "resume") {
			await this.ctx.storage.delete(pausedKey(code));
			console.log("[rhr] device resumed on the phone");
			return;
		}
		// A host leaving on purpose hands the device back now rather than making
		// the next session wait out a grace period meant for crashes.
		if (role === "host" && type === "release") {
			const held = await this.ctx.storage.get<Claim>(claimKey(code));
			if (held && held.generation === meta?.generation) {
				await this.ctx.storage.delete(claimKey(code));
				console.log("[rhr] host released its claim");
			}
			return;
		}
		// Direct WebRTC failed (e.g. symmetric cellular CGNAT): mint a dedicated
		// binary-WS fallback channel and hand it to both authenticated peers.
		if (role === "host" && type === "fallback_request") {
			const token = await mintFallbackToken(this.env);
			const external = this.env.FALLBACK_RELAY_URL?.replace(/\/+$/, "");
			const ready = JSON.stringify(
				external
					? { t: "fallback_ready", url: `${external}/f/${token}` }
					: { t: "fallback_ready", path: `/f/${token}` },
			);
			try {
				ws.send(ready);
			} catch {
				// Host closed while minting.
			}
			for (const device of this.ctx.getWebSockets(socketTag(code, "device"))) {
				try {
					device.send(ready);
				} catch {
					// Device closed while minting.
				}
			}
			console.log(
				`[rhr] fallback minted (${external ? "external" : "worker-do"})`,
			);
			return;
		}
		// Cache ONLY the device's info announcement for late-host replay. Pings
		// and other control text must NOT overwrite it (they used to, clobbering
		// the cached VM URI with "{"t":"ping"}").
		if (role === "device" && type === "info") {
			await this.ctx.storage.put({
				[infoKey(code)]: message,
				[infoAtKey(code)]: Date.now(),
				[infoGenKey(code)]: meta?.generation ?? 0,
			});
			console.log(`[rhr] cached device info gen=${meta?.generation ?? 0}`);
		}
		const peer: Role = role === "device" ? "host" : "device";
		const peers = this.ctx.getWebSockets(socketTag(code, peer));
		for (const other of peers) {
			try {
				other.send(message);
			} catch {
				// The peer socket died between getWebSockets and send (e.g. a
				// host CLI that crashed without a clean close). An unhandled
				// throw here would reject this handler and drop the SENDER's
				// connection too — the device then sees a connect→EOF loop.
				// Tolerate it; the dead peer's own close handler cleans up.
			}
		}
	}

	async webSocketClose(
		ws: WebSocket,
		code: number,
		_reason: string,
		clean: boolean,
	) {
		this.logDrop(ws, "close", code, clean);
		await this.onSocketGone(ws);
	}

	async webSocketError(ws: WebSocket, _error: unknown) {
		this.logDrop(ws, "error", -1, false);
		await this.onSocketGone(ws);
	}

	private handleFallbackMessage(
		ws: WebSocket,
		token: string,
		role: Role,
		message: string | ArrayBuffer,
	) {
		const size =
			typeof message === "string"
				? textEncoder.encode(message).byteLength
				: message.byteLength;
		const limit =
			typeof message === "string"
				? MAX_CONTROL_MESSAGE_BYTES
				: MAX_FALLBACK_BINARY_BYTES;
		if (size > limit) {
			ws.close(4003, "fallback message too large");
			return;
		}
		const peer: Role = role === "device" ? "host" : "device";
		for (const other of this.ctx.getWebSockets(`f:${token}|${peer}`)) {
			try {
				other.send(message);
			} catch {
				// Peer died between lookup and send; its close event cleans up.
			}
		}
	}

	private async onSocketGone(ws: WebSocket) {
		const { kind, code, role } = this.socketIdentity(ws);
		if (kind === "f") {
			const peer: Role = role === "device" ? "host" : "device";
			for (const other of this.ctx.getWebSockets(`f:${code}|${peer}`)) {
				try {
					other.close(1001, "fallback peer disconnected");
				} catch {
					// Already gone.
				}
			}
			return;
		}
		if (role === "host") {
			await this.onHostGone(ws);
		} else {
			await this.onDeviceGone(ws);
		}
		await this.forgetIfIdle(code, ws);
	}

	/**
	 * Drops a session's bookkeeping once neither end is connected.
	 *
	 * One object holds every session, and anyone can open a socket under a
	 * fresh code, so per-code keys that outlive their sockets would grow
	 * storage without bound. Generations only order sockets that are alive,
	 * so they can restart from zero. A claim in its grace period is left to
	 * the alarm, and a pause stays until the phone resumes.
	 */
	private async forgetIfIdle(code: string, closing: WebSocket) {
		const live = [
			...this.ctx.getWebSockets(socketTag(code, "host")),
			...this.ctx.getWebSockets(socketTag(code, "device")),
		].filter((socket) => socket !== closing);
		if (live.length > 0) return;
		await this.ctx.storage.delete([
			generationKey(code, "host"),
			generationKey(code, "device"),
			infoKey(code),
			infoAtKey(code),
			infoGenKey(code),
		]);
		if (await this.ctx.storage.get<Claim>(claimKey(code))) {
			await this.scheduleSweep();
		}
	}

	/** Wakes the object after the longest possible grace period. */
	private async scheduleSweep() {
		if ((await this.ctx.storage.getAlarm()) === null) {
			await this.ctx.storage.setAlarm(Date.now() + CLAIM_GRACE_MS + 1000);
		}
	}

	/** Deletes every claim whose grace period has run out. */
	async alarm() {
		const now = Date.now();
		const claims = await this.ctx.storage.list<Claim>({ prefix: "claim:" });
		let pending = false;
		for (const [key, claim] of claims) {
			const code = key.slice("claim:".length);
			const held = this.ctx.getWebSockets(socketTag(code, "host")).length > 0;
			if (held) continue;
			if (claim.expiresAt <= now) {
				await this.ctx.storage.delete(key);
			} else {
				pending = true;
			}
		}
		if (pending) await this.scheduleSweep();
	}

	/**
	 * Starts the grace clock when the holding host's socket ends.
	 *
	 * The claim outlives the socket so the CLI's recovery loop reconnects into
	 * what it already held. A host that never comes back simply lets the clock
	 * run out, which is what stops a crashed laptop from holding the phone
	 * against every other terminal.
	 */
	private async onHostGone(ws: WebSocket) {
		await this.scheduleSweep();
		const { code } = this.sessionOf(ws);
		const generation = this.metaOf(ws)?.generation ?? 0;
		const held = await this.ctx.storage.get<Claim>(claimKey(code));
		if (!held || held.generation !== generation) {
			console.log(
				`[rhr] ignoring stale host close gen=${generation} ` +
					`claimGen=${held?.generation ?? "none"}`,
			);
			return;
		}
		const expiresAt = Date.now() + CLAIM_GRACE_MS;
		await this.ctx.storage.put(claimKey(code), { ...held, expiresAt });
		console.log(
			`[rhr] host gone; claim held ${CLAIM_GRACE_MS / 1000}s for reconnect`,
		);
	}

	/**
	 * Tears the session down when the CURRENT device connection ends.
	 *
	 * An evicted socket's close event can arrive after its replacement is
	 * already serving — reconnects are routine, so this is the common case, not
	 * a rare race. Acting on role alone would let the outgoing connection
	 * delete the live device's cached info and hang up on its host, leaving a
	 * session that looks connected on both ends and moves no traffic.
	 */
	private async onDeviceGone(ws: WebSocket) {
		const { code, role } = this.sessionOf(ws);
		if (role !== "device") return;
		const generation = this.metaOf(ws)?.generation ?? 0;
		const current =
			(await this.ctx.storage.get<number>(generationKey(code, "device"))) ?? 0;
		if (generation !== current) {
			console.log(
				`[rhr] ignoring stale device close gen=${generation} current=${current}`,
			);
			return;
		}
		await this.ctx.storage.delete(infoKey(code));
		// Holding a phone that is gone helps nobody: the claim exists to stop
		// hosts stealing a phone from each other, and there is no phone to
		// steal. Releasing here also means the phone, when it comes back, is
		// not locked out by whichever host held it last.
		await this.ctx.storage.delete(claimKey(code));
		// The session is dead without a device: its tunnel channels are
		// half-open and the attached host's flutter attach would hang on
		// them forever. Drop the host too so the CLI's recovery loop wakes
		// up, re-dials, and re-pairs with the device when it returns.
		this.closeRole(code, "host", 1001, "device disconnected");
	}

	private closeRole(code: string, role: Role, wsCode: number, reason: string) {
		for (const ws of this.ctx.getWebSockets(socketTag(code, role))) {
			try {
				ws.close(wsCode, reason);
			} catch {
				// Already gone.
			}
		}
	}

	private logDrop(ws: WebSocket, how: string, code: number, clean: boolean) {
		const m = this.metaOf(ws);
		const secs = m ? Math.round((Date.now() - m.connectedAt) / 1000) : -1;
		console.log(
			`[rhr] ${m?.role ?? "?"} ${how} gen=${m?.generation ?? "?"} ` +
				`code=${code} clean=${clean} ` +
				`aliveSec=${secs} msgs=${m?.msgs ?? "?"} bytes=${m?.bytes ?? "?"}`,
		);
	}

	/** Session/fallback kind, id, and role recovered from the socket tag. */
	private socketIdentity(ws: WebSocket): {
		kind: "s" | "f";
		code: string;
		role: Role;
	} {
		const raw = this.ctx.getTags(ws)[0] ?? "|";
		if (raw.startsWith("f:")) {
			const [code, role] = raw.slice(2).split("|");
			return { kind: "f", code, role: role as Role };
		}
		const [code, role] = raw.split("|");
		return { kind: "s", code, role: role as Role };
	}

	/** Session and role, recovered from the tag fixed at acceptWebSocket. */
	private sessionOf(ws: WebSocket): { code: string; role: Role } {
		const { code, role } = this.socketIdentity(ws);
		return { code, role };
	}

	/**
	 * The host sockets on [code] that have been heard from recently. A silent
	 * one is closed here: its holder is gone, and keeping it would hold the
	 * phone until Cloudflare noticed.
	 */
	private liveHosts(code: string): WebSocket[] {
		const now = Date.now();
		return this.ctx.getWebSockets(socketTag(code, "host")).filter((ws) => {
			const heard = ws.deserializeAttachment() as Heard | null;
			const lastSeen = heard?.lastSeen ?? this.metaOf(ws)?.connectedAt ?? 0;
			if (now - lastSeen <= HOST_SILENT_MS) return true;
			console.log(
				`[rhr] host silent ${Math.round((now - lastSeen) / 1000)}s; closing`,
			);
			try {
				ws.close(1001, "host silent");
			} catch {
				// Already gone.
			}
			return false;
		});
	}

	private metaOf(ws: WebSocket): ConnMeta | null {
		const tag = this.ctx.getTags(ws)[1];
		return tag ? (JSON.parse(tag) as ConnMeta) : null;
	}
}

/** A control message's `t` field, or null when it has none. */
function messageType(message: string): string | null {
	try {
		const parsed: unknown = JSON.parse(message);
		if (typeof parsed !== "object" || parsed === null) return null;
		const type = (parsed as { t?: unknown }).t;
		return typeof type === "string" ? type : null;
	} catch {
		return null;
	}
}

/**
 * Whether a socket may open as [role] on [code].
 *
 * A typed code is its own credential. A rendezvous is a public name, so both
 * ends prove themselves: the host with a ticket from /account/connect,
 * which is issued only to a member, and the phone with its installation
 * secret, so nobody else can sit on its rendezvous and receive what a
 * host sends it.
 */
async function admits(
	env: Env,
	request: Request,
	code: string,
	role: Role,
): Promise<Response | null> {
	if (SESSION_CODE.test(code)) return null;
	const installationId = installationOf(code);
	if (installationId === null) {
		return new Response("not a session code", { status: 400 });
	}
	const admitted =
		role === "host"
			? await ticketOpens(env, request.headers.get(TICKET_HEADER), code)
			: await installationIsGenuine(
					env,
					installationId,
					request.headers.get(SECRET_HEADER),
				);
	return admitted
		? null
		: new Response(
				role === "host"
					? "this device is not on your account"
					: "this device could not prove itself",
				{ status: 401 },
			);
}

/** False once [address] has spent its budget on [limiter]. */
async function withinLimit(limiter: RateLimit, request: Request) {
	const address = request.headers.get("CF-Connecting-IP") ?? "unknown";
	return (await limiter.limit({ key: address })).success;
}

const tooManyRequests = () =>
	new Response("too many requests", {
		status: 429,
		headers: { "retry-after": "60" },
	});

export default {
	async fetch(request: Request, env: Env): Promise<Response> {
		const url = new URL(request.url);
		const seg = url.pathname.split("/").filter(Boolean);
		if (url.pathname === "/connect" && request.method === "GET") {
			return connectionPage();
		}
		if (seg.length === 1 && seg[0] === "healthz") {
			return new Response("ok");
		}
		// `rhr login` prints a URL for the user to open, and WorkOS hands
		// back one on its own auto-generated environment domain
		// (bright-dandelion-45.authkit.app) — a random name on someone else's
		// domain, in front of anyone signing in. A custom AuthKit domain is a
		// paid feature, but a redirect costs nothing: the CLI prints a URL on
		// ours, and this hop forwards to whatever WorkOS asked for.
		//
		// The destination is carried in ?to= rather than rebuilt here, because
		// the device-flow URL is issued per attempt and only the CLI has it.
		// Restricted to WorkOS hosts so this cannot be used as an open
		// redirect.
		if (seg.length === 1 && seg[0] === "login") {
			const to = url.searchParams.get("to");
			if (to === null) {
				return new Response("missing ?to=", { status: 400 });
			}
			let target: URL;
			try {
				target = new URL(to);
			} catch {
				return new Response("bad ?to=", { status: 400 });
			}
			// Exact hosts, not a suffix match. authkit.app is shared tenancy:
			// every WorkOS environment gets a subdomain, so allowing
			// *.authkit.app would forward to anyone else's login page from a
			// domain our users trust — a phishing hop wearing our name.
			const allowed =
				target.protocol === "https:" &&
				(target.hostname === AUTHKIT_HOST ||
					target.hostname === "api.workos.com");
			if (!allowed) {
				return new Response("refused: not a WorkOS URL", { status: 400 });
			}
			return Response.redirect(target.toString(), 302);
		}
		if (
			seg.length === 3 &&
			seg[0] === "f" &&
			(seg[2] === "device" || seg[2] === "host")
		) {
			if (request.headers.get("Origin") !== null) {
				return new Response("browser clients not allowed", { status: 403 });
			}
			if (!(await withinLimit(env.CONNECT_LIMIT, request))) {
				return tooManyRequests();
			}
			if (!(await verifyFallbackToken(env, seg[1]))) {
				return new Response("invalid fallback token", { status: 401 });
			}
			const id = env.SESSIONS.idFromName(fallbackShardName(env, seg[1]));
			return env.SESSIONS.get(id).fetch(request);
		}
		if (
			seg.length === 3 &&
			seg[0] === "s" &&
			(seg[2] === "device" || seg[2] === "host")
		) {
			const role: Role = seg[2];
			// Native clients (CLI, bridge) send no Origin header; a browser
			// always does. Rejecting it blocks cross-site WebSocket hijacking.
			if (request.headers.get("Origin") !== null) {
				return new Response("browser clients not allowed", { status: 403 });
			}
			if (!(await withinLimit(env.CONNECT_LIMIT, request))) {
				return tooManyRequests();
			}
			const refusal = await admits(env, request, seg[1], role);
			if (refusal) return refusal;
			// One object for every session, not one per code. A Durable Object
			// exists here only to hold idle sockets and introduce two peers;
			// spending an object per session buys nothing and multiplies them
			// with traffic. Signaling is a few kilobytes and a DO handles tens
			// of thousands of concurrent sockets, so a single instance covers
			// far more load than this will see — and when it stops doing so,
			// hashing the code across a fixed handful of shards is a one-line
			// change from here.
			const id = env.SESSIONS.idFromName(RELAY_OBJECT);
			return env.SESSIONS.get(id).fetch(request);
		}

		// Account routes. Ordinary HTTP, deliberately apart from the session
		// socket above: that one is native-clients-only, these are reached by a
		// phone redeeming an invite and a CLI holding the user's token.
		if (
			(seg[0] === "account" || seg[0] === "device") &&
			!(await withinLimit(env.ACCOUNT_LIMIT, request))
		) {
			return tooManyRequests();
		}
		if (seg.length === 2 && seg[0] === "account" && seg[1] === "invite") {
			if (request.method !== "POST") {
				return new Response("method not allowed", { status: 405 });
			}
			const signedIn = await accountForToken(
				env,
				request.headers.get("Authorization"),
			);
			if (!signedIn) return new Response("sign in first", { status: 401 });
			// The address is what the phone shows on its consent screen, so it
			// is refreshed from WorkOS before an invite carries it.
			const account = await refreshAccountEmail(env, signedIn);
			const invite = await createInvite(env, account.id);
			return Response.json({
				token: invite.token,
				expiresAt: invite.expiresAt,
				account: account.email,
			});
		}

		// Whose account an invite joins, for the phone's consent screen. The
		// invite token is a 128-bit bearer value, so answering anyone who
		// holds it reveals nothing they could not learn by redeeming it.
		if (seg.length === 2 && seg[0] === "device" && seg[1] === "invite") {
			const token = url.searchParams.get("token");
			const account = token ? await inviteAccount(env, token) : null;
			return account === null
				? Response.json({ error: "this invite is not valid" }, { status: 404 })
				: Response.json({ account });
		}

		if (seg.length === 2 && seg[0] === "device" && seg[1] === "join") {
			if (request.method !== "POST") {
				return new Response("method not allowed", { status: 405 });
			}
			const body = (await request.json().catch(() => null)) as {
				invite?: string;
				installationId?: string;
				secret?: string;
				label?: string;
			} | null;
			if (!body?.invite || !body.installationId || !body.secret) {
				return new Response("invite, installationId and secret are required", {
					status: 400,
				});
			}
			if (rendezvousFor(body.installationId) === null) {
				return new Response("not an installation id", { status: 400 });
			}
			const result = await redeemInvite(
				env,
				body.invite,
				body.installationId,
				body.secret,
				cleanLabel(body.label),
			);
			if (!result.ok) {
				return Response.json({ error: result.reason }, { status: 409 });
			}
			return Response.json({
				accountId: result.accountId,
				account: result.email,
				alreadyJoined: result.alreadyJoined,
			});
		}

		// Where to meet a device this account may use.
		//
		// Membership is checked here, before the CLI is told anything: an
		// account that has not been invited learns only that it cannot use this
		// device, not whether it exists or who has it. The answer carries a
		// short-lived ticket the relay requires at the socket; the CLI asks
		// again on every dial, so a removed membership stops working within
		// one ticket lifetime.
		if (seg.length === 2 && seg[0] === "account" && seg[1] === "connect") {
			const installationId = url.searchParams.get("installationId");
			if (!installationId) {
				return new Response("installationId is required", { status: 400 });
			}
			const account = await accountForToken(
				env,
				request.headers.get("Authorization"),
			);
			// Failing closed: an unverifiable token must never fall through to
			// an unauthenticated session on somebody's phone.
			if (!account) return new Response("sign in first", { status: 401 });
			const rendezvous = rendezvousFor(installationId);
			if (
				rendezvous === null ||
				!(await hasMembership(env, account.id, installationId))
			) {
				return new Response("this device is not on your account", {
					status: 403,
				});
			}
			const { ticket, expiresAt } = await mintTicket(
				env,
				rendezvous,
				account.id,
			);
			return Response.json({ rendezvous, ticket, expiresAt });
		}

		// The devices on the signed-in account, and removing one.
		if (seg.length === 2 && seg[0] === "account" && seg[1] === "devices") {
			const account = await accountForToken(
				env,
				request.headers.get("Authorization"),
			);
			if (!account) return new Response("sign in first", { status: 401 });

			if (request.method === "GET") {
				return Response.json({
					devices: await devicesForAccount(env, account.id),
				});
			}
			if (request.method === "DELETE") {
				const installationId = url.searchParams.get("installationId");
				if (!installationId) {
					return new Response("installationId is required", { status: 400 });
				}
				const removed = await endMembership(env, account.id, installationId);
				return Response.json({ removed });
			}
			return new Response("method not allowed", { status: 405 });
		}

		// The accounts a phone has joined, and leaving one. A phone holds no
		// token — it proves nothing beyond naming its own installation, which
		// is why these answer only about that installation and expose nothing
		// about an account beyond the address that named it on the consent
		// screen the user already saw on the phone.
		if (seg.length === 2 && seg[0] === "device" && seg[1] === "accounts") {
			const installationId = url.searchParams.get("installationId");
			if (!installationId) {
				return new Response("installationId is required", { status: 400 });
			}
			// An installation id names a phone but proves nothing — it travels
			// in device listings and logs. Without the secret, anyone who read
			// one could see which accounts that phone had joined, and remove it
			// from them.
			if (
				!(await installationIsGenuine(
					env,
					installationId,
					request.headers.get("x-rhr-installation-secret"),
				))
			) {
				return new Response("this device could not prove itself", {
					status: 401,
				});
			}
			if (request.method === "GET") {
				return Response.json({
					accounts: await accountsForInstallation(env, installationId),
				});
			}
			if (request.method === "DELETE") {
				const accountId = url.searchParams.get("accountId");
				if (!accountId) {
					return new Response("accountId is required", { status: 400 });
				}
				const left = await endMembership(env, accountId, installationId);
				return Response.json({ left });
			}
			return new Response("method not allowed", { status: 405 });
		}

		return new Response("not found", { status: 404 });
	},
} satisfies ExportedHandler<Env>;
