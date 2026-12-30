<script>
  import { getContext } from 'svelte'
  import { fade } from 'svelte/transition'

  const theme = getContext('theme')
</script>

<main in:fade={{ duration: 100 }}>
  <h1>About</h1>
  <p class="about" id="about">Loaded on demand, with Svelte in {theme.dark ? 'dark' : 'light'} colours.</p>
</main>

<style>
  .about { padding: 16px; border-radius: 12px; background: #dcfce7; color: #14532d; }
</style>
