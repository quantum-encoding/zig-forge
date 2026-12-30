import { useId, useState } from 'react'
import { useNavigate } from 'react-router'
import { useTasks } from './store.js'

export default function Form() {
  const [title, setTitle] = useState('')
  const [kind, setKind] = useState('work')
  const [urgent, setUrgent] = useState(false)
  const [size, setSize] = useState('small')
  const add = useTasks((s) => s.add)
  const navigate = useNavigate()
  const id = useId()
  const problem = title.length > 0 && title.trim().length < 3 ? 'At least three letters' : null

  function submit(e) {
    e.preventDefault()
    if (problem || !title) return
    add(`${title.trim()} (${kind}, ${size}${urgent ? ', urgent' : ''})`)
    navigate('/tasks')
  }

  return (
    <main>
      <h1>New task</h1>
      <form onSubmit={submit}>
        <div className="row">
          <label htmlFor={id}>Title</label>
          <input id={id} name="title" value={title} maxLength={40} onChange={(e) => setTitle(e.target.value.toUpperCase())} />
          <span id="length">{title.length}/40</span>
        </div>
        <div className="row">
          <select name="kind" value={kind} onChange={(e) => setKind(e.target.value)}>
            <option value="work">Work</option>
            <option value="home">Home</option>
          </select>
          <label><input type="checkbox" name="urgent" checked={urgent} onChange={(e) => setUrgent(e.target.checked)} /> Urgent</label>
          {['small', 'large'].map((s) => (
            <label key={s}><input type="radio" name="size" value={s} checked={size === s} onChange={() => setSize(s)} /> {s}</label>
          ))}
        </div>
        {problem && <p className="error" id="problem">{problem}</p>}
        <button id="save" disabled={!title || problem !== null}>Save</button>
      </form>
      <p id="echo">{title || 'Nothing yet'} / {kind} / {size} / {urgent ? 'urgent' : 'calm'}</p>
    </main>
  )
}
