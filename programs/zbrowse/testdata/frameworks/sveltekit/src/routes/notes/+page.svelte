<script>
  let { data } = $props()
</script>

<svelte:head><title>Notes</title></svelte:head>

<h1>Notes</h1>
<ul>
  {#each data.notes as n (n.id)}
    <li><a href="/notes/{n.id}" id={n.id}>{n.title}</a></li>
  {/each}
</ul>
