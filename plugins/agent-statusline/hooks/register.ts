import type { Register } from 'claude-code'
import { registerAgentRow } from './agent-row'
import { registerAutoCompact, reportAutoCompact } from './auto-compact'
import { registerFooter } from './footer'
import { registerPermissionMode, reportPermissionMode } from './permission-mode'

// Claude Code's one hooks module for this plugin (named by hooks/hooks.json).
// Codex reads hooks/activity-hooks.json through its manifest and never loads it.
export const register: Register = on => {
  on('session.start', async ($, e, next) => {
    const result = await next(e)
    await Promise.all([reportAutoCompact($), reportPermissionMode($)])
    return result
  })
  registerAgentRow(on)
  registerAutoCompact(on)
  registerFooter(on)
  registerPermissionMode(on)
}
