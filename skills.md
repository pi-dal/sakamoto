# Agent guide — sakamoto domain facts

- The macOS TUN stack defaults to `gvisor` on the owner's machine: `system` starts but does not route browser TCP. Do not switch the default without re-verifying real browser traffic.
- Validate TUI mouse input in a real PTY at both 110x30 and 72x20; SGR all-motion, right-click node menus, wheel scroll, bracketed paste and Tab navigation are the contract.
- Ask the owner before creating or pushing a public GitHub repository.
