import { useEffect, useId, useState } from 'react'

const people = [{ id: 'ada', name: 'Ada' }, { id: 'bob', name: 'Bob & Co' }, { id: 'eve', name: 'Eve' }]

export default function App() {
  const [live, setLive] = useState(false)
  const [filter, setFilter] = useState('')
  const [picked, setPicked] = useState(null)
  const id = useId()
  useEffect(() => setLive(true), [])
  const shown = people.filter((p) => p.name.toLowerCase().includes(filter.toLowerCase()))
  return (
    <main className="app">
      <h1>People</h1>
      <p id="live">{live ? 'Hydrated' : 'From the server'}</p>
      <div className="row">
        <label htmlFor={id}>Filter</label>
        <input id={id} name="filter" value={filter} onChange={(e) => setFilter(e.target.value)} />
        {filter && <button id="clear" onClick={() => setFilter('')}>Clear</button>}
      </div>
      <ul id="people">
        {shown.map((p) => (
          <li key={p.id} style={{ fontWeight: picked === p.id ? 700 : 400 }}>
            <button onClick={() => setPicked(p.id)}>Pick</button> {p.name}
          </li>
        ))}
      </ul>
      <p id="picked">Picked: {picked ?? 'nobody'}</p>
    </main>
  )
}
