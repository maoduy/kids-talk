// Real-time wake-ups over WebSocket: one Durable Object ("hub") holds every device's connection, hibernating
// while nothing happens (a sleeping hub costs nothing; the 'ping' → 'pong' keep-alive is answered without
// waking it). The protocol is deliberately small so another server can speak it too (voip.dadilo.com later):
//   GET /agent/ws (a child's device, Bearer token)  ·  GET /api/ws (a parent: session cookie or Bearer pt_…)
//   relay → device: {"t":"hello","ver":N} on connect, {"t":"ver","ver":N} when something changed
//   device → relay: "ping" every 30 s, relay answers "pong"
// The version is the same number /agent/wait and /api/wait (long-poll) return, so a device that falls back to
// long-poll, or reconnects, never misses a change: a version different from its own means "sync now".
import { DurableObject } from 'cloudflare:workers';

type Att = { key: string; at: number };   // key: 'd:<device id>' (a child's device), 'a:<app id>' / 'p' (parents)

export class Hub extends DurableObject {
  constructor(ctx: DurableObjectState, env: unknown) {
    super(ctx, env as never);
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair('ping', 'pong'));
  }

  // The Worker has checked who this is; tag: 'd:<id>' (wakes on that device's version) or 'p' (the parents).
  async fetch(req: Request): Promise<Response> {
    const u = new URL(req.url);
    const tag = u.searchParams.get('tag') || '';
    const key = u.searchParams.get('key') || tag;
    if (!/^(d:[a-z0-9-]{1,20}|p)$/.test(tag)) return new Response('tag?', { status: 400 });
    const [client, server] = Object.values(new WebSocketPair());
    this.ctx.acceptWebSocket(server, [tag]);
    server.serializeAttachment({ key, at: Date.now() } satisfies Att);
    // The newest version: the Worker's read, or a newer one that was notified while this was connecting.
    const ver = Math.max(Number(u.searchParams.get('ver')) || 0, (await this.ctx.storage.get<number>(`v:${tag}`)) || 0);
    server.send(JSON.stringify({ t: 'hello', ver }));
    return new Response(null, { status: 101, webSocket: client });
  }

  async notify(tag: string, ver: number): Promise<number> {
    await this.ctx.storage.put(`v:${tag}`, ver);
    const msg = JSON.stringify({ t: 'ver', ver });
    let n = 0;
    for (const ws of this.ctx.getWebSockets(tag)) {
      try { ws.send(msg); n++; } catch { /* closing */ }
    }
    return n;
  }

  private heard(ws: WebSocket): [string, number] | null {
    const a = ws.deserializeAttachment() as Att | null;
    return a ? [a.key, Math.max(a.at, this.ctx.getWebSocketAutoResponseTimestamp(ws)?.getTime() || 0)] : null;
  }

  // When each device was last heard (connect or last ping): key → ms. Connected ones, and the ones that left
  // (kept from their close, so "last seen" stays right although devices sync only every 30 min).
  async presence(): Promise<Record<string, number>> {
    const out: Record<string, number> = {};
    for (const [k, t] of await this.ctx.storage.list<number>({ prefix: 'seen:' })) out[k.slice(5)] = t;
    for (const ws of this.ctx.getWebSockets()) {
      const h = this.heard(ws);
      if (h) out[h[0]] = Math.max(out[h[0]] || 0, h[1]);
    }
    return out;
  }

  async webSocketMessage(ws: WebSocket, msg: string | ArrayBuffer) {
    if (msg === 'ping') ws.send('pong');   // only when the auto-response did not catch it
  }
  async webSocketClose(ws: WebSocket, code: number, reason: string) {
    const h = this.heard(ws);
    if (h && h[0] !== 'p') await this.ctx.storage.put(`seen:${h[0]}`, h[1]);
    try { ws.close(code === 1005 || code === 1006 ? 1000 : code, reason); } catch { /* already closed */ }
  }
  async webSocketError(ws: WebSocket) {
    try { ws.close(1011, 'error'); } catch { /* already closed */ }
  }
}
