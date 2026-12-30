<script>
  import { add } from './tasks.js'
  import { go } from './router.svelte.js'

  let title = $state('')
  let kind = $state('work')
  let urgent = $state(false)
  let size = $state('small')
  const problem = $derived(title.length > 0 && title.trim().length < 3 ? 'At least three letters' : null)
  const id = $props.id()

  function submit(e) {
    e.preventDefault()
    if (problem || !title) return
    add(`${title.trim()} (${kind}, ${size}${urgent ? ', urgent' : ''})`)
    go('/tasks')
  }
</script>

<main>
  <h1>New task</h1>
  <form onsubmit={submit}>
    <div class="row">
      <label for={id}>Title</label>
      <input {id} name="title" maxlength="40" bind:value={() => title, (v) => (title = v.toUpperCase())} />
      <span id="length">{title.length}/40</span>
    </div>
    <div class="row">
      <select name="kind" bind:value={kind}>
        <option value="work">Work</option>
        <option value="home">Home</option>
      </select>
      <label><input type="checkbox" name="urgent" bind:checked={urgent} /> Urgent</label>
      {#each ['small', 'large'] as s (s)}
        <label><input type="radio" name="size" value={s} bind:group={size} /> {s}</label>
      {/each}
    </div>
    {#if problem}<p class="error" id="problem">{problem}</p>{/if}
    <button id="save" disabled={!title || problem !== null}>Save</button>
  </form>
  <p id="echo">{title || 'Nothing yet'} / {kind} / {size} / {urgent ? 'urgent' : 'calm'}</p>
</main>
