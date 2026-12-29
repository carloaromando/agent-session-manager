# agent-session-manager

An ibuffer-style list of [agent-shell](https://github.com/xenodium/agent-shell)
sessions, grouped by project.

Open sessions come from `agent-shell-buffers`. Closed sessions come from a
per-agent backend; today only `pi` is registered, reading the session map kept
by the pi-acp adapter. Both lists are merged on the ACP session id, and the
open side wins. That means a live session already shows its dates and file
path while the agent is still working.

## Requirements

- Emacs 29.1 or newer
- `agent-shell` 0.60.0 or newer
- `transient` 0.4.0 or newer, for the `h` menu
- For the `pi` backend: the pi-acp adapter, with its session map at
  `~/.pi/pi-acp/session-map.json`

## Installation

### Nix

The flake exports an extension of the **Emacs package set**, not of nixpkgs.
The package is built with `trivialBuild` and needs `agent-shell` and
`transient`, which live in `emacsPackages` and have no top-level counterpart,
so applying it to `nixpkgs.overlays` fails with

```
callPackageWith: Function called without required argument "agent-shell"
```

Apply it where that scope is. With `emacsWithPackagesFromUsePackage`:

```nix
{
  inputs.agent-session-manager.url = "github:carloaromando/agent-session-manager";

  # ... in the module that builds Emacs:
  programs.emacs.package = pkgs.emacsWithPackagesFromUsePackage {
    config = ./emacs.el;
    package = pkgs.emacs29-macport;
    alwaysEnsure = true;
    override = inputs.agent-session-manager.overlays.emacsPackages;
  };
}
```

Composing it with extensions of your own:

```nix
override = lib.composeManyExtensions [
  inputs.agent-session-manager.overlays.emacsPackages
  (final: prev: { my-other-package = ...; })
];
```

Or against a package set you build yourself:

```nix
(pkgs.emacsPackagesFor pkgs.emacs29-macport).overrideScope
  inputs.agent-session-manager.overlays.emacsPackages
```

The package lives in that scope, which is what `alwaysEnsure` searches when it
reads `(use-package agent-session-manager ...)`. It is not added to `pkgs` or
to `pkgs.emacsPackages`.

### Manually

Put the file on your `load-path` and require it:

```elisp
(add-to-list 'load-path "/path/to/agent-session-manager")
(require 'agent-session-manager)
```

`agent-shell` must be installed and loadable.

### use-package

```elisp
(use-package agent-session-manager
  :ensure nil
  :bind ("C-c a" . agent-session-manager))
```

## Usage

Run `M-x agent-session-manager` to open the list. The buffer is grouped by
project root: projectile is used when it is active, otherwise the built-in
project.el. Sessions that belong to no project land in the `Free` group.

| Key     | Command                                         |
|---------|-------------------------------------------------|
| `RET`   | Open a live session, or resume a closed one     |
| `M-RET` | Resume a session, picking the agent yourself    |
| `TAB`   | Fold or unfold the project heading at point     |
| `n`     | Start a session on a file with your preferred agent |
| `M-n`   | Start a session on a file, picking the agent    |
| `t`     | Start a throwaway session in a scratch directory |
| `M-t`   | Start a throwaway session on a file             |
| `s`     | Keep the throwaway session at point             |
| `r`     | Rename the session at point                     |
| `d`     | Mark the session for deletion                   |
| `u`     | Remove the mark                                 |
| `U`     | Remove every mark                               |
| `x`     | Delete every marked session, after confirmation |
| `D`     | Delete the session at point, after confirmation |
| `a`     | Archive the session, or bring it back from the archive |
| `A`     | Show the archived sessions                      |
| `R`     | Show the sessions that are not archived         |
| `k`     | Kill the buffer without touching disk           |
| `w`     | Copy the ACP session id                         |
| `g`     | Refresh the list                                |
| `h`, `?`| Show every command in a transient menu          |
| `q`     | Close the list                                  |

The columns are Status, Name, Agent, Model, Created and Updated. For a live
session the model comes from agent-shell; for a closed one it comes from the
session transcript. Status is one of `ready`, `busy`, `blocked`, `starting`,
`temp`, `closed` or `missing`. A `missing` session has a map entry but no file on
disk, so `RET` refuses to open it.

Names you give sessions are stored in
`agent-session-manager-names-file`. Nothing is ever written into the
agent's own data. A name given to a session that has no id yet is kept in
memory and saved once the id appears; if the buffer is closed before that, the
name is lost.

Deleting a session moves its transcript to the trash first, then removes its
entry from the pi session map. Mark rows with `d` and run them with `x`, or
delete the row at point with `D`. Either way you confirm once, on a prompt that
names what is about to go. A marked session has its name turned red, as dired flags its own, while the
rest of the row keeps its colours. Marks survive a refresh and are dropped when
you switch views; `u` clears one and `U` clears them all.

## Throwaway sessions

`t` opens a session in agent-shell's temporary directory, and `M-t` opens one
on a file, in that file's project. While they are alive their status reads `temp`, in a colour of its own, so a
throwaway session is never mistaken for one you meant to keep. Both delete
themselves when their buffer is killed: transcript, map entry and name all go.
Changed your mind? `s` keeps the session at point: it stops being throwaway,
its status goes back to `ready`, and closing the buffer leaves it behind like
any other. An Emacs that dies without
killing the buffer never reaches that point, so the session stays behind and
can be removed with `d` and `x` like any other.

## The archive

`a` archives the session at point, which hides it from the normal list without
touching anything on disk: only its id is written to
`agent-session-manager-archive-file`. `A` shows the archive in the same buffer,
where `a` brings a session back, and `R` returns to the recent ones. A session
that still has a live buffer cannot be archived; close it with `k` first.

## Customization

| Variable | Default | Purpose |
|----------|---------|---------|
| `agent-session-manager-names-file` | `~/.emacs.d/agent-session-manager.eld` | Where session names are saved |
| `agent-session-manager-archive-file` | `~/.emacs.d/agent-session-manager-archive.eld` | Which sessions are archived |
| `agent-session-manager-pi-map-file` | `~/.pi/pi-acp/session-map.json` | Session map written by pi-acp |
| `agent-session-manager-free-group-name` | `"Free"` | Heading for sessions with no project |
| `agent-session-manager-name-max-width` | `48` | Width at which derived names are truncated |

## Caveats

The package reads a few internals of `agent-shell` that have no public
accessor, such as the session title and the preferred agent hook. These are
deliberate break points: if upstream renames them, the package fails loudly
instead of showing wrong data.

Closed sessions are only available for backends that register themselves.
Only the `pi` backend is included at the moment; other agents still appear
while their shell buffer is live.

Every command that starts a shell pins `agent-shell-session-strategy` to `new`
for the call, so the agent does not ask which of its existing sessions to open:
you already said new by pressing the key.

Columns are not sortable. Sorting would scatter the project headings, which
are entries like any other.

## License

BSD 3-Clause. See [LICENSE](LICENSE).
