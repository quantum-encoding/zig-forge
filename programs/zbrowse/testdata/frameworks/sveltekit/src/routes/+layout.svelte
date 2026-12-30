<script>
  import '../app.css'
  import { page } from '$app/state'

  let { children } = $props()
</script>

<div class="app">
  <nav>
    <a href="/" class:active={page.url.pathname === '/'}>Home</a>
    <a href="/notes" class:active={page.url.pathname.startsWith('/notes')}>Notes</a>
  </nav>
  {@render children()}
</div>
