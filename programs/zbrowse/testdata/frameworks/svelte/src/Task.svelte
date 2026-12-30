<script>
  import { remove, toggle } from './tasks.js'

  let { task } = $props()
  let opened = $state(0)
</script>

<li class:done={task.done} data-id={task.id}>
  <input type="checkbox" checked={task.done} onchange={() => toggle(task.id)} aria-label={task.title} />
  <!-- svelte-ignore a11y_click_events_have_key_events, a11y_no_static_element_interactions -->
  <span onclick={() => opened++}>{task.title}{opened > 0 ? ` (${opened})` : ''}</span>
  <button class="remove" onclick={() => remove(task.id)}>Remove</button>
</li>
