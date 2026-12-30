import { useEffect, useState } from 'react'
import { useTasks } from './store.js'

function Task({ task }) {
  const { toggle, remove } = useTasks()
  const [opened, setOpened] = useState(0)
  return (
    <li className={task.done ? 'done' : ''} data-id={task.id}>
      <input type="checkbox" checked={task.done} onChange={() => toggle(task.id)} aria-label={task.title} />
      <span onClick={() => setOpened(opened + 1)}>{task.title}{opened > 0 && ` (${opened})`}</span>
      <button className="remove" onClick={() => remove(task.id)}>Remove</button>
    </li>
  )
}

export default function Tasks() {
  const { tasks, state, error, load, reverse, sort } = useTasks()
  useEffect(() => {
    if (state === 'idle') load()
  }, [state, load])
  return (
    <main>
      <h1>Tasks</h1>
      <div className="row">
        <button id="reverse" onClick={reverse}>Reverse</button>
        <button id="sort" onClick={sort}>Sort</button>
        <button id="reload" onClick={() => load()}>Reload</button>
        <button id="broken" onClick={() => load('/missing.json')}>Broken address</button>
      </div>
      {state === 'loading' && <p id="state">Loading tasks…</p>}
      {state === 'failed' && <p id="state" className="error" role="alert">Could not load: {error}</p>}
      <ul id="tasks">{tasks.map((t) => <Task key={t.id} task={t} />)}</ul>
      <p id="left">{tasks.filter((t) => !t.done).length} left</p>
    </main>
  )
}
