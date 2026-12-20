import type { EngineInterface, On } from 'claude-code'

// Reports Claude Code's active permission mode to the renderer (SPEC
// REQ-SL-103). Claude Code omits `permission_mode` from its `statusLine`
// command payload, so without this the renderer cannot show `auto` vs
// `bypass` (or live Shift+Tab mode switches).
//
// `statusline permission-mode` stores the report in the per-session state the
// activity hooks use; render mode reads it when stdin carries no permission
// fields.

// The last report the renderer accepted. Module state, so a reload sends one
// fresh report.
let lastReport: string | undefined
let sessionId: string | undefined

export function registerPermissionMode(on: On): void {
  // Literal `{ plugin: 'engine', key: 'mode' }` is required by Claude Code's
  // mod loader and validator. Initial startup reporting is driven from
  // register.ts's single `session.start` hook.
  on('state.set', { plugin: 'engine', key: 'mode' }, async ($, e, next) => {
    const result = await next(e)
    if (typeof e.value === 'string' && e.value.length > 0) {
      await report($, e.value)
    }
    return result
  })
}

export async function reportPermissionMode($: EngineInterface): Promise<void> {
  try {
    const { value } = await $.state.get({ plugin: 'engine', key: 'mode' })
    if (typeof value === 'string' && value.length > 0) {
      await report($, value)
    }
  } catch (err) {
    $.ui.log(`agent-statusline: read engine.mode failed: ${String(err)}`, { to: 'debug' })
  }
}

async function report($: EngineInterface, mode: string): Promise<void> {
  const bin = (await $.env.get('AGENT_STATUSLINE_BIN')) || 'statusline'
  try {
    sessionId ??= await $.session.id()
    const payload = JSON.stringify({
      session_id: sessionId,
      permission_mode: { mode },
    })
    if (payload === lastReport) return
    const { exitCode } = await $.process.run([bin, 'permission-mode'], {
      stdin: payload,
      timeoutMs: 2000,
    })
    if (exitCode === 0) lastReport = payload
  } catch (err) {
    $.ui.log(`agent-statusline: ${bin} permission-mode failed: ${String(err)}`, { to: 'debug' })
  }
}
