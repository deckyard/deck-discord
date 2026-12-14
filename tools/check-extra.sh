#!/usr/bin/env bash
# SPDX-License-Identifier: LGPL-3.0-only
# SPDX-FileCopyrightText: Copyright (C) 2026 mplx <mplx@jennifer-lang.dev>
#
# The repo-specific check. Both workflows call this if it is executable.
#
# `DECK_VERSION` in src/discord.j goes into the User-Agent of every request
# (Discord asks bots to name their library and its version), so it has to be
# the release's own version: it must equal `package.version` in deck.toml.
#
# Usage: tools/check-extra.sh
set -euo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=tools/deck-lib.sh
source tools/deck-lib.sh
deck_load

code="$(sed -n 's/^def const DECK_VERSION as string init "\(.*\)";$/\1/p' src/discord.j)"
if [[ "$code" != "$DECK_VERSION" ]]; then
    echo "src/discord.j DECK_VERSION is '${code:-<missing>}', deck.toml says '$DECK_VERSION'" >&2
    exit 1
fi
echo "DECK_VERSION matches deck.toml ($DECK_VERSION)"
