# AfterTalk website

Use [Bun](https://bun.sh). From the repository root, run the following and open
[the local site](http://localhost:4321/AfterTalk/).

```sh
cd website
bun install
bun run dev
```

Run `bun run build`, `bun run check` and `bun run preview` to check the production site,
including Pagefind search. `bun run check` verifies internal links, fragments, image
files, theme pairs and the generated text files.

## Editing

- Edit the landing page in `src/pages/index.astro`. Starlight builds the guides
  from `src/content/docs/docs/`. Add each new slug to `src/navigation.mjs`.
- Write plain Markdown with a title and description. The text endpoints in
  `src/pages/[file].ts` follow the same guide order. The full export includes
  the guide bodies with absolute links. Both exports link to the
  [technical reference](../docs/REFERENCE.md).
- Use the GitHub Pages project path `/AfterTalk/` for guide links. Prebuild
  and predev copy the [test matrix](../docs/test-matrix/) unchanged and sync
  the hero and native Wayland screenshots from [docs/screenshots](../docs/screenshots/).
  Restart the dev server to refresh these files.
- The pairs in `public/gui/{light,dark}/` are real AfterTalk captures, cropped to
  the window. Use matching captures from a clean profile for both appearances,
  with the same filename and alt text.
- `public/classic/` holds real Mac OS 9.2.2 captures. `file-sharing.png` and
  `program-linking.png` are full-screen captures from a disposable VM.
  `internet-explorer.png`, `macip-tcpip.png` and `chooser-printer.png` are
  single windows cropped, without other changes, from captures in the
  [test matrix](../docs/test-matrix/artifacts/).
- Icons in `src/assets/icons/` come from the Pixel Icons Prime set. Copy only
  the icons you use, with `fill="currentColor"` and
  `shape-rendering="crispEdges"` so they follow the light and dark themes.
- Code examples render as Platinum windows. `astro.config.mjs` gives every
  block a title bar, and `src/docs.css` draws it.

## Deployment

Select **GitHub Actions** as the repository’s Pages source before the first
deployment. [The workflow](../.github/workflows/pages.yml) builds pull requests
and deploys only from main. The published root is
`https://codebutler.github.io/AfterTalk/`.
