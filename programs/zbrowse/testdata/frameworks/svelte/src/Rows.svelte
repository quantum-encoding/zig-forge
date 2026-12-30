<script>
  let rows = $state.raw([])
  const make = (n) => Array.from({ length: n }, (_, i) => ({ id: i, text: `Row ${i}` }))
</script>

<main>
  <h1>Rows</h1>
  <div class="row">
    <button id="fill" onclick={() => (rows = make(1000))}>Fill</button>
    <button id="reverse" onclick={() => (rows = [...rows].reverse())}>Reverse</button>
    <button id="swap" onclick={() => (rows = rows.map((r, i) => (i === 1 ? rows[998] : i === 998 ? rows[1] : r)))}>Swap</button>
    <button id="clear" onclick={() => (rows = [])}>Clear</button>
  </div>
  <ul id="rows">{#each rows as r (r.id)}<li>{r.text}</li>{/each}</ul>
</main>
