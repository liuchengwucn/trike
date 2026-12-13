# Third-party software and assets

The code, fonts and color themes Trike includes, where they come from, and their licenses.
Settings → Acknowledgements shows this file. Trike itself is under the MIT License (`LICENSE` at
the root of its repository). The license texts follow the lists, grouped where they are identical,
with the components each covers in its heading.

## Code

### Ghostty (libghostty)

- In: `libghostty.a` in `GhosttyKit.xcframework`, from libghostty-spm 2.2.2026120701
- Source: https://github.com/ghostty-org/ghostty, commit e92100b9874c33aa8a1d6b27304a19758ca42e04,
  with the patches in libghostty-spm
- License: MIT (full text below). Copyright (c) 2024 Mitchell Hashimoto, Ghostty contributors
- Built into libghostty with it, each under its own license (full texts below):
  - FreeType 2.13.2 (https://freetype.org): the FreeType License (FTL). Portions of this
    software are copyright © 2023 The FreeType Project (www.freetype.org). All rights reserved.
    Its BDF and PCF drivers carry their own MIT-style notices; its gzip module uses the zlib
    License.
  - libpng 1.6.43 (https://github.com/pnggroup/libpng): PNG Reference Library License version 2
  - zlib 1.3.1 (https://zlib.net): zlib License
  - Oniguruma 6.9.9 (https://github.com/kkos/oniguruma): BSD 2-Clause
  - simdutf 9.0.0 (https://github.com/simdutf/simdutf): MIT (offered as Apache-2.0 or MIT)
  - Highway 1.2.0 (https://github.com/google/highway): BSD 3-Clause (offered as Apache-2.0 or
    BSD-3-Clause)
  - Wuffs 0.4.0-alpha.10 (https://github.com/google/wuffs): MIT (offered as Apache-2.0 or MIT)
  - stb_image 2.28 (https://github.com/nothings/stb): MIT (offered as MIT or public domain)
  - libxev (https://github.com/mitchellh/libxev, commit 819ffa180ca20e31c7eded74e2e1aceb1eab557f):
    MIT
  - z2d 0.13.2 (https://github.com/vancluever/z2d): Mozilla Public License 2.0. Its source code
    is available at https://github.com/vancluever/z2d, commit
    8787d71bac42d9aab00428ccb37a4fd453418761.
  - zig-objc (https://github.com/mitchellh/zig-objc, commit
    3352c12a868f8787ab71bf2ca6eab9fcfb635c52): MIT
  - uucode (https://github.com/jacobsandlund/uucode, commit
    1fb73433bba5d93366c57f23ff2e9d7939746500): MIT, with code under Bjoern Hoehrmann's MIT
    notice and Unicode data under the Unicode License v3
  - The Zig standard library and compiler-rt (Zig 0.17, https://ziglang.org): MIT
  - Fonts: JetBrains Mono 2.304, Inconsolata 3.001 and Kawkab Mono 0.501 (SIL Open Font License
    1.1), and Symbols Nerd Font 3.4.0 (as Symbols Nerd Font Mono below)

### libghostty-spm 2.2.2026120701

- In: the GhosttyKit and GhosttyTerminal Swift modules, the `xterm-ghostty` terminfo entry and
  the bash and zsh shell integration in `GhosttyKit_GhosttyTerminal.bundle`
- Source: https://github.com/Lakr233/libghostty-spm
- License: MIT (full text below). Copyright (c) 2026 @Lakr233
- The shell integration includes bash-preexec (https://github.com/rcaloras/bash-preexec): MIT,
  Copyright (c) 2017 Ryan Caloras and contributors

### DisplayLink 3.0.1

- Source: https://github.com/Lakr233/DisplayLink
- License: MIT (full text below). Copyright (c) 2024 Lakr Aream

### Tailscale 1.106.5

- In: `Tailnet.xcframework`, built with gomobile from `Tailnet/go`
- Source: https://github.com/tailscale/tailscale
- License: BSD 3-Clause, plus Tailscale's patent grant (full texts below). Copyright (c) 2020
  Tailscale Inc & contributors
- The Go modules linked into the iOS binary (`go list -deps` for iOS with the build tags in
  `Tailnet/build.sh`), with their licenses (full texts below):
  - filippo.io/edwards25519 v1.2.0: BSD 3-Clause
  - github.com/fxamacker/cbor/v2 v2.9.3: MIT
  - github.com/gaissmai/bart v0.29.0: MIT
  - github.com/go-json-experiment/json v0.0.0-20260820222146-c27c302e5fc3: BSD 3-Clause
  - github.com/golang/groupcache v0.0.0-20241129210726-2c02b8208cf8: Apache License 2.0
  - github.com/google/btree v1.1.3: Apache License 2.0
  - github.com/hdevalence/ed25519consensus v0.2.0: BSD 3-Clause
  - github.com/huin/goupnp v1.3.0: BSD 2-Clause
  - github.com/klauspost/compress v1.20.2: BSD 3-Clause and the other licenses in its LICENSE
    file; `internal/snapref`: BSD 3-Clause; `zstd/internal/xxhash`: MIT
  - github.com/pires/go-proxyproto v0.15.0: Apache License 2.0
  - github.com/tailscale/peercred v0.0.0-20250107143737-35a0c7bd7edc: BSD 3-Clause
  - github.com/tailscale/wireguard-go v0.0.0-20261204003109-5d2f71d36889: MIT. Copyright (C)
    2017-2023 WireGuard LLC
  - github.com/x448/float16 v0.8.4: MIT
  - go4.org/mem v0.0.0-20240501181205-ae6ca9944745: Apache License 2.0
  - go4.org/netipx v0.0.0-20260823151212-3075585bcbeb: BSD 3-Clause
  - golang.org/x/crypto v0.61.0, golang.org/x/exp v0.0.0-20260908205506-85c1c2202aba,
    golang.org/x/mobile v0.0.0-20261210021432-8278c22f72ca (gomobile's bindings),
    golang.org/x/net v0.65.0, golang.org/x/oauth2 v0.37.0, golang.org/x/sync v0.25.0,
    golang.org/x/sys v0.51.0, golang.org/x/term v0.49.0, golang.org/x/text v0.45.0,
    golang.org/x/time v0.16.0: BSD 3-Clause, plus Google's patent grant (the Go license)
  - gvisor.dev/gvisor v0.0.0-20261117040555-0303b2605d5e: Apache License 2.0, some files MIT or
    BSD (its LICENSE file). Copyright The gVisor Authors
- The Go runtime and standard library (Go 1.27.5, https://go.dev): BSD 3-Clause, plus Google's
  patent grant. Copyright 2009 The Go Authors

## Fonts and color themes

### JetBrains Mono 2.304

- Files: `Fonts/JetBrainsMono-Regular.ttf`, `Fonts/JetBrainsMono-Bold.ttf` (from `fonts/ttf/` in
  `JetBrainsMono-2.304.zip`)
- Source: https://github.com/JetBrains/JetBrainsMono/releases/tag/v2.304
- License: SIL Open Font License 1.1 (full text below)
- Copyright 2020 The JetBrains Mono Project Authors

### Symbols Nerd Font Mono 3.5.1

- File: `Fonts/SymbolsNerdFontMono-Regular.ttf` (from `NerdFontsSymbolsOnly.zip`)
- Source: https://github.com/ryanoasis/nerd-fonts/releases/tag/v3.5.1
- License: MIT (full text below)
- Copyright (c) 2014 Ryan L McIntyre
- The glyphs come from these icon sets, each under its own license (as listed in the font's
  README):
  - Codicons 0.0.45 (Microsoft, https://github.com/microsoft/vscode-codicons): CC BY 4.0,
    https://creativecommons.org/licenses/by/4.0/
  - Font Awesome 6.5.1 (Fonticons, Inc., https://github.com/FortAwesome/Font-Awesome): CC BY 4.0,
    https://creativecommons.org/licenses/by/4.0/
  - Material Design Icons (Pictogrammers, https://github.com/Templarian/MaterialDesign-Font):
    Apache License 2.0 (full text below)
  - Pomicons 1.001 (https://github.com/gabrielelana/pomicons): Copyright (c) 2021, Gabriele Lana,
    with Reserved Font Name Pomicons; SIL Open Font License 1.1 (full text below)
  - Weather Icons 2.0.10 (https://github.com/erikflowers/weather-icons): icons by Erik Flowers,
    original designs by Lukas Bischoff; SIL Open Font License 1.1 (full text below)
  - Font Logos 1.3.0 (https://github.com/lukas-w/font-logos): The Unlicense (full text below);
    the brand icons are trademarks of their respective owners
  - MIT: Devicons, Font Awesome Extension, Octicons, Seti UI, Powerline Extra Symbols, Powerline
    Symbols, Power Symbols IEC, and extra glyphs from Hack

### Terminal color themes

- Files: `Settings/Themes/*.theme` (Ghostty theme format, unchanged)
- Source: https://github.com/mbadolato/iTerm2-Color-Schemes, folder `ghostty/`, commit
  fc1d21af4bdca222fcff1ec7f0e65c97094edd4e
- License: MIT (full text below). Copyright (c) 2011 to Present Mark Badolato. The copyright of
  each theme belongs to its author.
- Bundled as (upstream name in parentheses where it differs): Catppuccin Mocha, Catppuccin Latte,
  Tokyo Night (TokyoNight), Tokyo Night Day (TokyoNight Day), Dracula, Nord, Gruvbox Dark, Gruvbox
  Light, One Dark (Atom One Dark), One Light (Atom One Light), Solarized Dark (iTerm2 Solarized
  Dark), Solarized Light (iTerm2 Solarized Light), Kanagawa Wave, Kanagawa Lotus, Rose Pine, Rose
  Pine Dawn, GitHub Dark (GitHub Dark Default), GitHub Light (GitHub Light Default), Everforest
  Light (Everforest Light Med), Ayu Light.


---

# License texts

