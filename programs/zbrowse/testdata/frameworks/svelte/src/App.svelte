<script>
  import { setContext } from 'svelte'
  import { go, route } from './router.svelte.js'
  import Counter from './Counter.svelte'
  import Tasks from './Tasks.svelte'
  import Form from './Form.svelte'

  const theme = $state({ dark: false })
  setContext('theme', theme)

  const links = [['/', 'Counter'], ['/tasks', 'Tasks'], ['/form', 'Form'], ['/about', 'About']]
  const path = $derived(route.path === '/index.html' ? '/' : route.path)

  function follow(e) {
    e.preventDefault()
    go(e.currentTarget.getAttribute('href'))
  }
</script>

<div class={['app', { dark: theme.dark }]}>
  <nav>
    {#each links as [to, name] (to)}
      <a href={to} class:active={path === to} aria-current={path === to ? 'page' : undefined} onclick={follow}>{name}</a>
    {/each}
    <button id="theme" onclick={() => (theme.dark = !theme.dark)}>{theme.dark ? 'Light' : 'Dark'}</button>
  </nav>
  {#if path === '/'}
    <Counter />
  {:else if path === '/tasks'}
    <Tasks />
  {:else if path === '/form'}
    <Form />
  {:else if path === '/about'}
    {#await import('./About.svelte')}
      <p id="loading">Loading…</p>
    {:then { default: About }}
      <About />
    {/await}
  {:else if path === '/rows'}
    {#await import('./Rows.svelte') then { default: Rows }}
      <Rows />
    {/await}
  {:else}
    <h1>Not found</h1>
  {/if}
</div>
