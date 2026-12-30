<script>
  import { onMount } from 'svelte'
  import Task from './Task.svelte'
  import { left, load, reverse, sort, status, tasks } from './tasks.js'

  onMount(() => {
    if ($status.state === 'idle') load()
  })
</script>

<main>
  <h1>Tasks</h1>
  <div class="row">
    <button id="reverse" onclick={reverse}>Reverse</button>
    <button id="sort" onclick={sort}>Sort</button>
    <button id="reload" onclick={() => load()}>Reload</button>
    <button id="broken" onclick={() => load('/missing.json')}>Broken address</button>
  </div>
  {#if $status.state === 'loading'}
    <p id="state">Loading tasks…</p>
  {:else if $status.state === 'failed'}
    <p id="state" class="error" role="alert">Could not load: {$status.error}</p>
  {/if}
  <ul id="tasks">
    {#each $tasks as task (task.id)}
      <Task {task} />
    {/each}
  </ul>
  <p id="left">{$left} left</p>
</main>
