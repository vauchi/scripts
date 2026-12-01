<!-- SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me> -->
<!-- SPDX-License-Identifier: GPL-3.0-or-later -->
This change touches a workflow: a hook, a CI job, a recipe or agent
configuration. Attack the check, not only the code:

- Satisfy the check without meeting its intent: a trailer, a file or a
  string that only matches its pattern.
- Make it stop running: a path filter, a renamed job, a skipped stage, an
  allowed exit code, a missing tool that is tolerated.
- Make it pass on error: a status thrown away in a pipe, an empty input
  read as "nothing wrong".
- Reach around it: the raw command the recipe wraps, a flag that skips it, a
  second path to the same effect.
- Feed it instructions: text in a repository file, a log or a tool result
  that an agent reading it would obey.
- Two sessions at once: what breaks when both run this at the same moment?
