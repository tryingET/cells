# Pi Codex accounts

An optional companion to `nodecode-openai-codex`. It exposes existing Pi
Codex subscriptions as separate providers. Discovery defaults to off. The
native Codex login remains available under its original name.

| Pi credential key | Nodecode provider |
| --- | --- |
| `openai-codex` | `pi-openai-codex` |
| `openai-codex-2` | `pi-openai-codex-2` |

A numbered account works on its own. There is no fallback to another key.
An existing provider configured under a conflicting name keeps that name.
Pi accounts keep separate thread IDs and turn routing tokens in the same
chat. A successful rescan clears them and invalidates outstanding logins.

## Setup

1. Install the native Codex cell and this folder as sibling cells. Use a
   Node.js version supported by your Pi installation. The gateway must
   be able to run `node`.
2. Sign in through Pi. Choose a trusted installation of
   `@earendil-works/pi-coding-agent`. The package directory contains its
   `package.json` and `dist`. Set the absolute directory below or set
   `NODECODE_PI_PACKAGE_DIR` in the gateway environment.
3. Add this section to Nodecode's `config.jsonc` and restart the gateway.

```jsonc
{
  "openai-codex-pi": {
    "discovery": "on",
    "package_dir": "/opt/pi/node_modules/@earendil-works/pi-coding-agent"
  }
}
```

Open `/models` and select a provider. Run `/codex-pi status` for the
account count. Run `/codex-pi refresh` after changing sign-ins, then
refresh `/models`. Setting `discovery` to `"off"` and restarting disables
the integration. Remove the folder to uninstall it.

## What the helper can access

The helper uses `auth.json` in `PI_CODING_AGENT_DIR` or `~/.pi/agent`.
An optional absolute `auth_file` overrides that path. The file must exist.
The helper checks the exact Pi SDK pin and supports both a nested SDK and
a hoisted sibling. It does not search for Pi on PATH.

Discovery reads the store under Pi's lock and returns only matching OAuth
key names. A busy store leaves the previous inventory intact. The helper
resolves one exact account through a private pipe. Only Pi's installed
OAuth code may rotate its grant and write it back. The gateway runs that
code with the operator's privileges. Trust the selected installation.

The cell never rewrites Nodecode's configuration or copies Pi's credentials
into Nodecode's auth file. It accepts neither API keys nor custom endpoints
for these accounts. Do not run the helper manually against a real store.
Its standard output can contain an access token.

## Offline checks

From the repository root, run the native tests against the pinned host.

```sh
.github/test-cell.sh providers/nodecode-openai-codex-pi
node --test providers/nodecode-openai-codex-pi/test/pi-auth-test.mjs
```

With `NODECODE_PI_PACKAGE_DIR` set, run the installed SDK tests with
`node --test providers/nodecode-openai-codex-pi/test/pi-auth-sdk-test.mjs`.
The optional ASDF test system `nodecode-openai-codex-pi/pipe-test` also
needs the selected Pi package. Both use temporary synthetic sign-ins. The
SDK tests replace HTTP locally. No live subscription is required.

For a Linux smoke test, put the two provider folders next to each other.
Set `NODECODE_PI_PACKAGE_DIR` and run
`bash providers/nodecode-openai-codex-pi/test/installed-entry-smoke.sh`.
It runs the installed Nodecode binary with no network in a disposable
home. It switches between two synthetic accounts and exercises failover.
