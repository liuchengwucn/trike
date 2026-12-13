# Trike design rules

Every color, type size, spacing, radius and control size on screen comes from
`App/Trike/Design/Tokens.swift`. A view that needs a value the tokens do not have is a broken view,
not a special case: add the token (and a line here) instead of writing a literal. The floating
controls live in `App/Trike/Design/FloatingControls.swift`.

## The terminal is the paper

The terminal page is the terminal's own background, edge to edge, under the safe areas too. Nothing
sits on a band of a second grey: the top bar, the banners and the dock float over the paper and
never cover terminal text (the terminal area starts below the top bar). The list is grouped paper
(`page`) with cards (`surface`).

## Color

One accent (iOS blue) on grey surfaces, in a light and a dark set. Surfaces are told apart by
lightness; a hairline is decoration, never the edge of a control. No gradients, no glow.

| Token | Light | Dark | Job |
| --- | --- | --- | --- |
| `page` | `#F2F2F7` | `#0A0A0B` | the grouped background |
| `surface` | `#FFFFFF` | `#161618` | a card, a sheet |
| `raised` | `#FFFFFF` | `#242427` | a floating circle or pill |
| `key` | `#E9E9EF` | `#232326` | a key plate |
| `keyOn` | `#DCE7FB` | `#12345C` | an armed key, a selected segment |
| `keyDown` | `#D1D1D8` | `#3A3A3E` | a key under the finger |
| `line` | `#D9D9DE` | `#2C2C2E` | hairlines, the rim of a floating control |
| `ink` | `#1C1C1E` | `#F2F2F7` | titles, body, glyphs |
| `muted` | `#63636A` | `#98989F` | labels, secondary detail |
| `accent` | `#0A62E8` | `#0A84FF` | links, buttons, the live dot, the selection |
| `onAccent` | `#FFFFFF` | `#FFFFFF` | text on an accent plate (a locked modifier, a lit chord) |
| `ok` | `#137A3D` | `#30D158` | online, running, a direct path |
| `amber` | `#9A6300` | `#FFD60A` | waiting, a relay, a warning |
| `danger` | `#C7162B` | `#FF453A` | failure, removal |
| `tile` | `#F2F0EB` | `#E9E7E2` | the plate behind a program glyph |
| `tileInk` | `#1C1C1E` | `#1C1C1E` | a program glyph |

`floating` is `raised` at 86 % over `.regularMaterial`; `shadow` is 18 % black in light mode and
none in dark mode, where `raised` and `line` do its job.

On the terminal page: `terminalFallback` (black) is the paper before any terminal has drawn;
`scrim` (35 % black) dims a frozen screen while it reloads; `paneDivider` (`muted` at 50 %) is the
1 pt line between the panes of a split window, since `line` can match a dark terminal background.
The page's controls take the light or dark set by the terminal background's luminance, not by the
phone's appearance.

**Status colors mean one thing each.** Green: online, running, a direct connection. Amber: waiting
for the user, a relayed connection, a warning. Red: a failure, or an action that removes something.
Nothing else is green, amber or red; the accent is never used for a status.

## Type

Five sizes, five jobs, nothing else. Each is a system text style whose default size is the one
listed, so every non-terminal screen follows Dynamic Type.

| Token | Size | Style | Job |
| --- | --- | --- | --- |
| `display` | 28 | `.title`, bold | an empty screen |
| `title` | 20 | `.title3`, semibold | a host, a sheet title |
| `body` | 17 | `.body` | a row's title |
| `group` | 15 | `.subheadline`, medium | a session's label, a key, a chip |
| `detail` | 13 | `.footnote` | details, banners, toasts |
| `mono` | 13 | `.footnote`, monospaced | paths, chords (`C-c`), figures |

Monospace is for paths, figures and chords, never for a label, a control or a heading. The
terminal's own font is a separate setting.

## Space, radius, size

- Spacing steps: `xs` 4, `s` 8, `m` 12, `l` 16 (the page margin), `xl` 24.
- Radii: `card` 12, `sheet` 20, `key` 8. Floating controls are circles and capsules.
- Sizes: `touch` 44 (the minimum hit target), `circle` 44, `capsule` 52, `tile` 32 (a row's program
  tile), `smallTile` 22 (a pane chip), `key` 40 (a key bar key), `row` 56 (a home row's minimum
  height), `dot` 8 (a status mark), `smallDot` 6 (the unread dot after a session's tab count), `badgeRing` 2 (the rim cut around a tile's status mark),
  `workingRing` 1.5, `workingDot` 4 and `workingDotGap` 3 (the working marks, see "Status marks"),
  `topBar` 56 (the terminal page's top bar), `paneOutline` 1.5 (the focused pane in a split
  window), `layoutHint` 56 (the layout hint's width) and `layoutHintAspect` 10/16 (its fixed
  landscape 16:10 box, the Mac window), `hintGap` 2 and `hintStroke` 1 (between and
  around the hint's panes; `Radius.hintPane` 2 rounds them), `paneTile` 16 (a pane's line in a
  tab card), `tabCard` 150 and `tabCardHeight` 128 (a tab card's minimum width, the grid's
  adaptive column, and height), `currentOutline` 2 (the current tab's card), `popoverWidth` 540
  and `popoverHeight` 620 (the tab grid as a popover on iPad), `keyGap` 6 (between two key plates),
  `pageDot` 5 (the key bar's page dots), `joystick` 64 and `joystickKnob` 24 (the joystick's pad and
  its knob).
- A program tile's corner is a quarter of its side (`Radius.tile(_:)`, 8 at 32 pt); the letter on a
  tile without a glyph is half the plate, semibold rounded (`Font.tileLetter(_:)`), fixed like the
  plate.

## Program tiles

The app draws its own marks (`Design/ProgramIcon.swift`); no product logos. Each glyph sits on a
24-unit grid, takes 78 % of the plate, and is stroked once at 1.75 units with round caps and joins,
in `tileInk`. At most one accent per glyph: only the shell's `>_`, in `ok`. The plate is light in
both appearances, so the glyph resolves its colors in light mode. The pane's status mark (below)
sits at the top-right corner, cut out of what the tile sits on by a `badgeRing` rim that also fills
the working ring's hole; done and idle show none.

## Status marks

One mark, one meaning, everywhere (tiles, session headers, the tab grid's session capsules):

- **Working**: a hollow `accent` ring, `dot` across, stroked `workingRing` (1.5) wide (`StatusMark`).
- **Waiting** for the user: a solid `amber` dot. **Error**: a solid `danger` dot.
- **Unread**: a solid `accent` dot (`smallDot` after a session's tab count), trailing a row. A solid
  blue dot never means working.

Marks are static. Only the activity view's Working rows, which have room, add three `accent` dots
(`workingDot` 4, `workingDotGap` 3) lit one after another under the time (`WorkingDots`); still,
all lit, under Reduce Motion. Marks are decorative: the row or tile speaks the state.

## The home

Two keylines carry the list: the tiles' column (the host's computer, a session's name, a window's
tile) and the titles' (the host's name, a window's name), where the hairlines start too. The
trailing controls (the host's ⋯, a session's fold chevron, a row's chevron) end on one edge. Window
rows are at least `row` high; the card is `surface`, a selected row `keyOn`.

## Floating controls

- `FloatingCircleButton`: one SF Symbol in a 44 pt circle.
- `FloatingCapsule`: a 52 pt pill with 6 pt of horizontal inset, holding `CapsuleButton`s
  (44 pt square targets; a selected one sits on `keyOn` in `accent`).
- `BannerCapsule`: an icon in a status color, one or two lines of `detail` text, an optional action
  in `accent`. Banners float below the top bar.
- `ToastCapsule`: the same without the icon, at the bottom; it goes after 5 s.

All of them share one look (`floatingSurface`): `floating` fill over `.regularMaterial`, a 0.5 pt
`line` rim, and the light-mode shadow. iOS 18 has no Liquid Glass; `Material` stands in for it, and
no iOS 26 glass API is used.

## The key bar

UIKit takes the same values from `Tokens.UIPalette` (the `Palette` is made from it) and
`Tokens.UIFonts`: `group` (15, medium) on a key, 17 for a key of one character, `mono` (13) for a
chord. Page dots are `ink` for the group in view and `dotOff` (`muted` at 40 %) for the rest. The bar
is transparent and floats on the terminal's paper like the dock it replaces: a circle for ✎, a pill for the keys (with page dots under it when there are several groups), a pill
for the joystick and keyboard-hide, all `floatingSurface`, in the paper's light or dark look. Keys are
glyphs on the pill (SF Symbols for arrows, Tab, Return and the modifiers); a plate shows under a key
only for a state: `keyDown` pressed, `keyOn` with an `accent` glyph armed, `accent` with `onAccent`
locked. C-c's label is `danger` while the pane's program works or waits. The ctrl grid is a `raised`
card with a rim; the lit cell is `accent`. The joystick's pad lights the quarter of its rim being
sent in `accent`.

## The compose box

It takes the key bar's place and floats on the paper the same way, in the paper's light or dark
look: a `FloatingCapsule` with close (×) and attach (📎), then the text in a `floatingSurface` box
that is a capsule at one line and grows to six lines (corner radius `capsule / 2`). The text is
`body` in `ink` (`Tokens.UIFonts.body`, which follows Dynamic Type), the placeholder `muted`, the
caret `accent`; one line is centred in a `touch`-high line, `m` from the leading edge, so the
one-line box is exactly `capsule` high. The send key (↑ in a filled circle, `display` regular) is
`accent` when there is text to send and `muted` otherwise, on a 44 pt target inset 4 pt from the box's edge all round.

## Touch and accessibility

- Everything that can be tapped has a hit target of at least 44 × 44 pt, however small its plate is
  drawn.
- Every icon control has an accessibility label that names its action; a toggle also speaks its
  state; a selected segment carries the selected trait.

## Motion

System motion only: sheets, the chevron's rotation when a section folds, `.snappy` for small state
changes, move-and-fade for toasts and banners. No custom springs, no decorative animation. The one
status animation is the activity view's working dots, still under Reduce Motion.

## Words

Every user-visible string is an English key in `App/Trike/Localizable.xcstrings` with translations
into Simplified Chinese (`zh-Hans`), Traditional Chinese (`zh-Hant`, Taiwan usage), Japanese (`ja`)
and Korean (`ko`), added in the same change as the view. Dates, relative times and file sizes use
the system formatters. `tools/check-strings.py` fails if a key in any of the three catalogs
(`Localizable`, `InfoPlist`, `AppShortcuts`) lacks one of the five languages or its placeholders
differ from English. `Localizable` and `AppShortcuts` are kept by hand: every key carries
`"extractionState" : "manual"` (the checker requires it) so Xcode's background sync leaves it alone.
If Xcode still rewrites them (untranslated `%@` keys, keys marked stale), restore with `git checkout`.

Translations use each platform's own words where Apple has one (设置 / 設定 / 設定 / 설정,
拷贝 / 拷貝 / コピー / 복사, 完成 / 完成 / 完了 / 완료) and keep product and technical names in English:
Rex, Rex.app's setting names, Tailscale and its setting names, tailnet, MagicDNS, Mac, git, OSC.
Chinese and Japanese quote UI names in “” / 「」 / 「」; Korean in ‘’.

### Glossary

| English | zh-Hans | zh-Hant | ja | ko |
|---|---|---|---|---|
| host | 主机 | 主機 | ホスト | 호스트 |
| session | 会话 | 工作階段 | セッション | 세션 |
| tab (a Rex window) | 标签页 | 分頁 | タブ | 탭 |
| pane | 窗格 | 窗格 | ペイン | 창 |
| block (not user-facing) | 块 | 區塊 | ブロック | 블록 |
| key bar | 键栏 | 按鍵列 | キーバー | 키 막대 |
| compose box | 输入框 | 輸入框 | 入力欄 | 입력란 |
| attach | 附件 | 附件 | 添付 | 첨부 |
| upload | 上传 | 上傳 | アップロード | 업로드 |
| changes (git) | 改动 | 變更 | 変更 | 변경 사항 |
| staged | 已暂存 | 已暫存 | ステージ済み | 스테이징됨 |
| unstaged | 未暂存 | 未暫存 | 未ステージ | 스테이징 안 됨 |
| untracked | 未跟踪 | 未追蹤 | 未追跡 | 추적 안 됨 |
| commit | 提交 | 提交 | コミット | 커밋 |
| port forwarding | 端口转发 | 連接埠轉送 | ポートフォワーディング | 포트 포워딩 |
| built-in Tailscale | 内置 Tailscale | 內建 Tailscale | 内蔵Tailscale | 내장 Tailscale |
| take over (a tab from the Mac) | 接管 | 接管 | 引き継ぐ | 가져오기 |
| release (lift the finger) | 松手 | 放開 | 指を離す | 손을 떼기 |
| unread | 未读 | 未讀 | 未読 | 읽지 않음 |
| working | 运行中 | 執行中 | 実行中 | 실행 중 |
| waiting | 等待中 | 等待中 | 待機中 | 대기 중 |
| server | 服务器 | 伺服器 | サーバ | 서버 |
| folder / file | 文件夹 / 文件 | 資料夾 / 檔案 | フォルダ / ファイル | 폴더 / 파일 |
| connect / connection | 连接 | 連線 | 接続 | 연결 |
| device | 设备 | 裝置 | デバイス | 기기 |
| dictate | 听写 | 聽寫 | 音声入力 | 받아쓰기 |
| clipboard | 剪贴板 | 剪貼板 | クリップボード | 클립보드 |
| sign in / log out | 登录 / 退出登录 | 登入 / 登出 | ログイン / ログアウト | 로그인 / 로그아웃 |
| repository / branch | 仓库 / 分支 | 儲存庫 / 分支 | リポジトリ / ブランチ | 저장소 / 브랜치 |
