# numor.gs

The numor.gs website and brand kit.

- `brand/`: logos, icons and favicons.
- `site/`: the website, an [Astro](https://astro.build) static site. It is live at <https://numor.gs>.

## Run the site locally

```bash
cd site
npm install
npm run dev        # http://localhost:4321, reloads on save
npm run build      # production build into site/dist/
npm run preview    # serve the production build
```

The numor.gs intro plays on the first home-page visit of a browser tab. Open a new tab to see it again.

## Deploy to numor.gs

Every push to `main` that touches `site/` builds the site and deploys it to Cloudflare Workers (`.github/workflows/deploy.yml`). It needs `CLOUDFLARE_API_TOKEN` and `CLOUDFLARE_ACCOUNT_ID` as secrets of the `production` environment, which only `main` can use. `site/cloudflare.config.ts` binds `numor.gs` to the `numor-gs-site` Worker.

To deploy by hand, sign in once to the Cloudflare account that owns `numor.gs` (`npx cf auth create numor`, then `npx cf auth activate numor` in `site/`), then:

```bash
cd site
npm ci
npm run build
npx cf deploy ./dist
```

## Where things live

| URL | Source |
| --- | --- |
| `/` | `site/src/pages/index.astro` (single-screen layout: large studio wordmark, content buttons, and a horizontal game slider at the bottom) |
| `/<game>/` | `site/src/content/games/<game>.md`: front matter for data, body for the About text |
| `/<game>/about/`, `/screenshots/`, `/faq/` and the three below | The same game page with that panel open. Made by `site/src/pages/[game]/[...panel].astro` |
| `/<game>/support/` | `site/src/content/game-support/<game>.md`, or a general text without it (store "Support URL") |
| `/<game>/privacy/` | `site/src/content/game-privacy/<game>.md` (store "Privacy policy URL") |
| `/<game>/terms/` | `site/src/content/game-terms/<game>.md` (no page without it) |
| `/about/`, `/support/`, `/privacy/` | `site/src/pages/*.md` |
| Contact email, studio tagline | `site/src/site.ts` |

Pages with `draft: true` in their front matter show a "Draft" notice until it is removed.

## Layout preference (soft rule)

Aim for every page to fit in a single viewport, without scrolling the page. Prefer buttons that reveal content in the existing layout or tabs over adding sections below the fold. Content can scroll inside a tile or panel. Keep text readable and content accessible; page scrolling is an acceptable exception for small screens, enlarged text, or long documents when a single-screen layout would compromise usability.

Home, About, Help, and Privacy share the same large studio wordmark and navigation. A Home icon is the first button below the wordmark, followed by About, Get help, and Privacy; Home returns to the games. The tagline belongs to the home page content and disappears on other pages. Content pages add a `numor.gs / About` style breadcrumb using the original Numor Display typeface at the wordmark's visual size. On narrow screens, the breadcrumb wraps beneath the wordmark; Home reserves no empty title row, and the buttons move smoothly when the title appears or disappears. Astro's client router fades between the plain content below without reloading the page. Long documents scroll below the header; the wordmark and buttons slide up to reclaim the top spacing while reading and return when scrolled back to the top. The home slider stays at the bottom and supports swiping, horizontal scrolling, and arrow keys without navigation buttons. The intro reveals the page in stages after the animated logo lands in the header. There is no top-right navigation, and the footer copyright sits at the bottom right. Game pages retain their compact headers. The display webfont and its licence live in `site/public/assets/fonts/`.

Game pages keep a Home icon followed by About, Screenshots, FAQ, Support, Privacy, and Terms buttons below the store badges. These smoothly replace the hero artwork with content directly in the right side of the existing tile; Home returns to the artwork. About shows the full text and facts; FAQ uses expandable questions. Long content scrolls inside the tile. Only individual screenshots use pagination.

## Add a game

1. Put its images in `site/public/assets/games/<game>/`: `hero.webp` (square, transparent), `icon.webp`, `screens/*.webp`, and its font if it has one.
2. Copy `site/src/content/games/frosted-cake-sort.md` to `<game>.md` and fill it in. The file name becomes the URL, and `order` sets its position (the lowest number appears first in the home slider).
3. Add `<game>.md` in `site/src/content/game-privacy/`, and in `game-terms/` and `game-support/` if it has them.
4. Optional: give it a custom title treatment in `site/src/components/wordmarks/` and register it in `wordmarks/index.ts`. Otherwise its name is set in its font.

The home slider and game listing in the full footer pick the new game up automatically.
