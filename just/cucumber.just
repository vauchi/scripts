# SPDX-FileCopyrightText: 2026 Mattia Egloff <mattia.egloff@pm.me>
# SPDX-License-Identifier: GPL-3.0-or-later

# Import from the workspace justfile; [no-cd] also permits running this file
# directly from the workspace root while reviewing private#1448.
[group('tools')]
[no-cd]
cucumber-worklist:
    python3 -I scripts/scripts/cucumber-step-map.py worklist --steps core/vauchi-app/tests/steps --features features --tests core
