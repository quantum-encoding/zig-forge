<script>
  import { onMount } from 'svelte'

  let count = $state(0)
  let ticks = $state(0)
  let width = $state(0)
  let box

  $effect(() => {
    document.title = `Count ${count}`
  })

  $effect(() => {
    count
    width = Math.round(box.getBoundingClientRect().width)
  })

  onMount(() => {
    const id = setInterval(() => (ticks = Math.min(ticks + 1, 3)), 100)
    return () => clearInterval(id)
  })
</script>

<main>
  <h1>Counter</h1>
  <div class="row">
    <button id="less" disabled={count === 0} onclick={() => count--}>−</button>
    <strong id="count" bind:this={box}>{count}</strong>
    <button id="more" onclick={() => count++}>+</button>
    <button id="twice" onclick={() => { count++; count++ }}>+2</button>
  </div>
  {#if count >= 3}<p class="note" id="note">That is {count} already.</p>{/if}
  <p id="ticks">Ticks: {ticks}</p>
  <p id="measured">{width > 0 ? 'Measured' : 'Not measured'}</p>
</main>
