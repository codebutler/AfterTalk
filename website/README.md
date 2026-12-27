# AfterTalk website

Use Node 24. From the repository root, run the following and open
[the local site](http://localhost:4321/AfterTalk/).

```sh
cd website
npm ci
npm run dev
```

Run `npm run build` and then `npm run preview` to check the production site,
including Pagefind search. The build checks internal links, fragments, image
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
- The remaining pairs in `public/gui/{light,dark}/` are real AfterTalk demo
  captures from [PR #191](https://github.com/codebutler/AfterTalk/pull/191).
  Use matching captures from a clean profile for both appearances, with the
  same filename and alt text. Keep original Classic Mac captures unchanged.

## Deployment

Select **GitHub Actions** as the repository’s Pages source before the first
deployment. [The workflow](../.github/workflows/pages.yml) builds pull requests
and deploys only from main. The published root is
`https://codebutler.github.io/AfterTalk/`.
