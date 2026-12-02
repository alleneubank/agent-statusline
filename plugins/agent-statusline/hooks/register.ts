import type { Register } from 'claude-code'
import { registerAgentRow } from './agent-row'
import { registerAutoCompact } from './auto-compact'
import { registerFooter } from './footer'

// Claude Code's one hooks module for this plugin (named by hooks/hooks.json).
// Codex reads hooks/activity-hooks.json through its manifest and never loads it.
export const register: Register = on => {
  registerAgentRow(on)
  registerAutoCompact(on)
  registerFooter(on)
}
