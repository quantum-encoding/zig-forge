import { useEffect, useLayoutEffect, useRef, useState } from 'react'

export default function Counter() {
  const [count, setCount] = useState(0)
  const [ticks, setTicks] = useState(0)
  const [width, setWidth] = useState(0)
  const box = useRef(null)

  useEffect(() => {
    document.title = `Count ${count}`
  }, [count])

  useEffect(() => {
    const id = setInterval(() => setTicks((t) => (t < 3 ? t + 1 : t)), 100)
    return () => clearInterval(id)
  }, [])

  useLayoutEffect(() => {
    setWidth(Math.round(box.current.getBoundingClientRect().width))
  }, [count])

  return (
    <main>
      <h1>Counter</h1>
      <div className="row">
        <button id="less" disabled={count === 0} onClick={() => setCount(count - 1)}>−</button>
        <strong id="count" ref={box}>{count}</strong>
        <button id="more" onClick={() => setCount((c) => c + 1)}>+</button>
        <button id="twice" onClick={() => { setCount((c) => c + 1); setCount((c) => c + 1) }}>+2</button>
      </div>
      {count >= 3 ? <p className="note" id="note">That is {count} already.</p> : null}
      <p id="ticks">Ticks: {ticks}</p>
      <p id="measured">{width > 0 ? 'Measured' : 'Not measured'}</p>
    </main>
  )
}
