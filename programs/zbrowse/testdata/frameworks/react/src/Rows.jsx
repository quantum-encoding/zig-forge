import { useState } from 'react'

const make = (n) => Array.from({ length: n }, (_, i) => ({ id: i, text: `Row ${i}` }))

export default function Rows() {
  const [rows, setRows] = useState([])
  return (
    <main>
      <h1>Rows</h1>
      <div className="row">
        <button id="fill" onClick={() => setRows(make(1000))}>Fill</button>
        <button id="reverse" onClick={() => setRows([...rows].reverse())}>Reverse</button>
        <button id="swap" onClick={() => setRows(rows.map((r, i) => (i === 1 ? rows[998] : i === 998 ? rows[1] : r)))}>Swap</button>
        <button id="clear" onClick={() => setRows([])}>Clear</button>
      </div>
      <ul id="rows">{rows.map((r) => <li key={r.id}>{r.text}</li>)}</ul>
    </main>
  )
}
