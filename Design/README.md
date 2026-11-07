# NyaTerminal identity

## The mark

Chosen direction: **two-line ❯** (proposal v4, option 2).

The icon reads like a two-line shell prompt. The first line is a cat-eared `~`,
which stands for the shell's home directory and for the "~" at the end of "nya~".
The second line is the `❯` arrow that starship and pure use, followed by a cursor.

- White background. Only the strokes carry colour.
- Macaron palette: pink `#f29bb2` for the cat, mint `#7ecfb3` for `❯`, lavender `#ae9be6` for the cursor.
- Dark appearance: background `#241e2b`. The design files lift each stroke colour 18% toward white.
- Stroke width 7 in a 200-unit box, with round caps and joins.
- The static icon shows the frame where the cursor `_` is visible. On a web page the cursor may blink.
- At 16 and 32 px, the design files use a simplified version: no eyes, and strokes 1.45× thicker.

## The name and the lockup

The name is **Nya Terminal**, wherever a person reads it: the menu bar, the Dock, the home screen, About. Identifiers keep
`nyaterminal` (the bundle identifier, the URL scheme, the data directory).

The lockup is the mark, the "nya" wordmark and "terminal", left to right, at 64, 50 and 30 to the wordmark's 50, with 10 between
them (`Proposals/v4-square.html`). The app draws it as `BrandLockup` in `Sources/DesignSystem/Brand.swift`. The top of the iOS sidebar
shows it without the mark: "nya" and "terminal" only.

## Files

| Path | What it is |
| --- | --- |
| `AppIcon/make_icon.py` | Holds the only copy of the geometry. It writes every file below. |
| `AppIcon/nyaterminal-icon-light.svg`, `-dark.svg` | The 1024 px full-bleed icon. The OS applies the rounded mask. |
| `AppIcon/nyaterminal-icon-small-light.svg`, `-small-dark.svg` | The simplified version for 16 and 32 px. |
| `AppIcon/nyaterminal-mark.svg` | The mark on a transparent background, for use inside the app or in documents. |
| `AppIcon/nya-wordmark.svg` | The shared "nya" wordmark: the n has cat ears, and the y ends in a tail. Every Nya app can use it. |
| `../Apps/Shared/AppIcon.icon` | The Icon Composer bundle that both app targets build from. |
| `Proposals/v1…v4-*.html` | The design rounds that led here. Open one in a browser to compare palettes, line weights and sizes. |

## Changing the icon

Edit the numbers in `AppIcon/make_icon.py`, then run:

```sh
python3 Design/AppIcon/make_icon.py
xcodegen generate
```

The `.icon` bundle has one flat layer, with glass, shadow and translucency turned off,
so the line art keeps its colours. Its fill switches to the dark background in dark mode.
Xcode builds the older-OS fallbacks (the macOS `.icns`, the iOS PNGs) from the bundle.
Because those fallbacks come from the full design, the simplified 16/32 px version
exists only as a design file and does not ship in the app.
