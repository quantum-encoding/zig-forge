<script>
  import { onMount } from 'svelte'

  let live = $state(false)
  let count = $state(0)
  let name = $state('world')
  onMount(() => (live = true))
</script>

<svelte:head><title>SvelteKit</title></svelte:head>

<h1>Hello {name}</h1>
<p id="live">{live ? 'Hydrated' : 'From the server'}</p>
<div class="row">
  <input name="name" bind:value={name} />
  <button id="count" onclick={() => count++}>Clicked {count}</button>
</div>
