# Applications as they are built today

Four small applications, built for production by the tools their authors would use. The tests load
the files in `*/dist` with scripts on, click and type in them, and need no network.

| Folder | Built with | What it uses |
|---|---|---|
| `react` | React 19.3.1, React Router 8.5.5, Zustand 5.1.1, Vite 8.4.6 | state, effects, context, a store, keyed lists reordered, a form with controlled inputs, routing with the history API, `lazy()` with its own CSS, `fetch` with loading and error states |
| `svelte` | Svelte 5.63.1, Vite 8.4.6 | the same application with runes, stores, bindings, a transition and `{#await import()}` |
| `react-ssr` | React 19.3.1, Vite 8.4.6 | a page rendered by `renderToString` and hydrated |
| `sveltekit` | SvelteKit 3.7.0, Svelte 5.63.1, adapter-static 4.0.2, Vite 8.4.6 | prerendered pages, hydrated, with client-side navigation and loaded data |

`build.sh` makes `dist` again from the sources here and the versions in each `package-lock.json`.
`LICENSES.md` has the licences of the packages whose code is in the built files.

## A thousand rows

The page `/rows` of `react` and `svelte`, optimised build on an Apple M5, script and layout together,
in milliseconds. zbrowse: processor time, best of five runs. Brave: from the click to the laid out page.

| | React, zbrowse | React, Brave | Svelte, zbrowse | Svelte, Brave |
|---|---|---|---|---|
| Fill | 27 | 9 | 13 | 12 |
| Reverse | 28 | 7 | 95 | 30 |
| Swap two | 29 | 6 | 11 | 2 |
| Clear | 4 | 2 | 1 | 2 |
