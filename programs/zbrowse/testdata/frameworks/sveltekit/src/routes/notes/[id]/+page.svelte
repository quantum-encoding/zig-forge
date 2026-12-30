<script>
  let { data } = $props()
</script>

<svelte:head><title>{data.title}</title></svelte:head>

<h1>{data.title}</h1>
<p id="text">{data.text}</p>
<a href="/notes" id="back">All notes</a>
