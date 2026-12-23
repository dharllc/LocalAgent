'use strict';

const { spawn } = require('node:child_process');

// As with MCP servers, a quit handler alone cannot cover Force Quit. The Mac
// holds the only writer to stdin. A watcher keeps the read end on descriptor 3
// while the shell replaces itself with foreground Serve. Closing the app (even
// with SIGKILL) ends the read. Only this invocation's private group is signalled.
const watch = `
  exec 3<&0
  ( {
    trap '' TERM
    exec >/dev/null 2>&1
    read -r -u 3 _
    kill -TERM -- -$$
    /bin/sleep 1
    kill -KILL -- -$$
  } &! )
  exec command -- "$@" </dev/null 3<&-
`;

function spawnWatched(executable, args, env) {
  // detached creates a new process group whose ID is the shell's PID ($$).
  // Arguments are positional, never interpreted as shell source. Node closes
  // child.stdin on exit, so a failed Serve leaves no permanent watcher either.
  return spawn('/bin/zsh', ['-f', '-c', watch, 'localagent-serve', executable, ...args], {
    detached: true,
    env,
    stdio: ['pipe', 'pipe', 'ignore'],
  });
}

module.exports = { spawnWatched };
