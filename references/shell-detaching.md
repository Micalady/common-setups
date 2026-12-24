# Detaching processes from the shell

Ways to start something so it keeps running after the terminal is closed
(`exit`, or clicking the window's X), from quick-and-dirty to most robust.
Works in bash and zsh unless noted; `sh` lacks `disown`, `&!` and `&>`.

## Quick comparison

| Method | Survives closing the terminal | Survives logout | Output goes to | Stop it with |
| --- | --- | --- | --- | --- |
| `cmd &` | No, usually (gets SIGHUP) | No | the terminal | `kill %1` or `kill PID` |
| `nohup cmd > log 2>&1 &` | Yes | Usually\* | `log` | `kill PID` |
| `cmd > log 2>&1 & disown` | Yes | Usually\* | `log` | `kill PID` |
| `cmd > log 2>&1 &!` (zsh) | Yes | Usually\* | `log` | `kill PID` |
| `setsid -f cmd ...` | Yes, always | Usually\* | wherever you redirect it | `kill PID` |
| `systemd-run --user ...` | Yes | Only with lingering | the journal | `systemctl --user stop UNIT` |
| `sudo systemd-run ...` | Yes | Yes | the journal | `sudo systemctl stop UNIT` |
| `tmux new -d ...` | Yes, and you can reattach | Usually\* | the tmux window | `tmux kill-session -t NAME` |

None of them survive a reboot; that's a real service's job.

\* Logout: systemd-logind's `KillUserProcesses` decides. It's off by default on
most distros (NixOS included), so leftovers survive logout. With it on, only
`systemd-run` units outside your session survive.

Find a PID later: `pgrep -af cmd`.

## Why plain `&` isn't enough

Closing the terminal sends SIGHUP to the shell, and the shell passes it on to
its jobs, which kills them. On a plain `exit`, zsh does the same by default
(option `HUP`); bash only does if `shopt -s huponexit` is on. Even a job that
survives the hangup dies or misbehaves when it next writes to the terminal
that's gone, so always redirect the output too.

## Redirection basics

```sh
cmd > file 2>&1      # stdout to file, then stderr to wherever stdout goes (file)
cmd 2>&1 > file      # WRONG order: stderr goes to the terminal, stdout to file
cmd &> file          # bash/zsh shorthand for > file 2>&1 (not in sh)
cmd < /dev/null      # never reads from the terminal (would stop the job, or eat keystrokes)
cmd > /dev/null 2>&1 # discard all output
```

## nohup

```sh
nohup cmd arg1 arg2 > ~/cmd.log 2>&1 &
nohup sh -c 'cmd1 | cmd2' > ~/cmd.log 2>&1 &   # nohup covers one command; wrap pipelines
```

* Makes the command ignore SIGHUP. If you don't redirect, output goes to `nohup.out`.
* It's still one of the shell's jobs (`jobs` lists it), so zsh still warns
  "you have running jobs" on `exit`; exiting again is fine.

## `& disown` (and zsh's `&!`)

```sh
cmd > ~/cmd.log 2>&1 & disown      # disown the job just started
cmd > ~/cmd.log 2>&1 & disown -a   # disown every job
cmd > /dev/null 2>&1 &!            # zsh: start and disown in one go (&| is the same)
```

* Removes the job from the shell's job table, so the shell never sends it
  SIGHUP. Unlike `nohup`, the process doesn't ignore SIGHUP itself: if
  something else sends one, it dies.
* bash's `disown -h` keeps the job listed but still skips the SIGHUP.

## Grouping, and hiding the `[1] 12345` line

```sh
{ cmd1; cmd2; } > /dev/null 2>&1 &   # one redirect for the whole group, incl. "command not found"
( cmd > /dev/null 2>&1 & )           # no job line: the job belongs to a subshell that exits at once
```

* `{ ...; }` needs the spaces and the final `;`.
* `( ... & )` leaves the shell with no job to report, hangup, or warn about.
  For a truly silent start that survives anything:
  `( setsid -f cmd < /dev/null > /dev/null 2>&1 & )`.

## setsid: fully cut off from the terminal

```sh
setsid -f env -i PATH=/usr/local/bin:/usr/bin:/bin sh -c 'cd / && command1 | command2' < /dev/null > /dev/null 2>&1
```

| Piece | What it does |
| --- | --- |
| `setsid` | Runs the command in a **new session** with no controlling terminal, so a terminal hangup can't reach it at all |
| `-f` | Always fork, so the prompt comes back straight away (`-w` instead waits and returns its exit code) |
| `env -i` | Starts with an **empty environment**: no `HOME`, `USER`, `LANG`, `WAYLAND_DISPLAY`, ... Add what it needs: `env -i HOME="$HOME" PATH=...` |
| `PATH=...` | The only variable it gets, so commands can be found |
| `sh -c '...'` | A shell to run the pipeline and `&&` in (setsid itself runs one program) |
| `cd /` | Doesn't hold the current folder busy (you can't unmount a drive something has as its working directory) |
| `< /dev/null` | Never reads the terminal |
| `> /dev/null 2>&1` | Never writes to it; use a log file instead of `/dev/null` to keep the output |

The redirections are on `setsid`, and everything it starts inherits them.

**NixOS:** that `PATH` doesn't work there. `/bin` holds only `sh` and
`/usr/bin` only `env`, so `command1` isn't found
(`sh: line 1: cat: command not found`). Use
`PATH=/run/current-system/sw/bin` (system packages), plus
`/etc/profiles/per-user/$USER/bin` for per-user ones, or keep yours with
`PATH="$PATH"`.

## systemd-run: a background job you can check on

```sh
systemd-run --user --unit=my-job --collect cmd arg1 arg2       # as you
sudo systemd-run --unit=my-job --collect cmd arg1 arg2         # as root, system-wide

journalctl --user -u my-job -f     # follow its output (drop --user for system units)
systemctl --user status my-job     # is it running?
systemctl --user stop my-job       # stop it (sends SIGTERM, then SIGKILL)
```

* systemd starts it, outside your terminal and login session: closing the
  terminal does nothing to it. A `--user` unit stops when your last session
  ends unless lingering is on (`loginctl enable-linger $USER`); a system unit
  runs until it finishes or is stopped.
* Output goes to the journal, not to a file you have to remember.
* `--collect` removes the unit when it exits, even if it failed (the journal keeps its logs).
* It doesn't inherit your shell's variables: pass them with `--setenv=NAME=value`,
  e.g. `--setenv=PATH="$PATH"`.
* `-p` sets unit properties: `-p Nice=10`, `-p SuccessExitStatus=130`.
* Without `--unit`, systemd picks a name like `run-u123` and prints it.

## tmux: detached, but you can come back to it

```sh
tmux new -d -s my-job 'cmd arg1 arg2'   # start it in a detached session
tmux attach -t my-job                   # look at it (Ctrl+b, then d, to leave it running)
tmux ls                                 # list sessions
```

## Which one to use

* A quick one-off you don't need to check on: `cmd > log 2>&1 &!` (zsh) or `& disown`.
* Must survive the terminal no matter what: `setsid -f`.
* Want to check on it, follow its output, or stop it cleanly: `systemd-run`.
* Want to watch its output later: `tmux`.
