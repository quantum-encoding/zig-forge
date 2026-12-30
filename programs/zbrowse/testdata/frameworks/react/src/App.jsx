import { lazy, Suspense } from 'react'
import { NavLink, Route, Routes } from 'react-router'
import { ThemeProvider, useTheme } from './theme.jsx'
import Counter from './Counter.jsx'
import Tasks from './Tasks.jsx'
import Form from './Form.jsx'

const About = lazy(() => import('./About.jsx'))
const Rows = lazy(() => import('./Rows.jsx'))

function Shell() {
  const { dark, flip } = useTheme()
  return (
    <div className={dark ? 'app dark' : 'app'}>
      <nav>
        <NavLink to="/">Counter</NavLink>
        <NavLink to="/tasks">Tasks</NavLink>
        <NavLink to="/form">Form</NavLink>
        <NavLink to="/about">About</NavLink>
        <button id="theme" onClick={flip}>{dark ? 'Light' : 'Dark'}</button>
      </nav>
      <Suspense fallback={<p id="loading">Loading…</p>}>
        <Routes>
          <Route path="/" element={<Counter />} />
          <Route path="/index.html" element={<Counter />} />
          <Route path="/tasks" element={<Tasks />} />
          <Route path="/form" element={<Form />} />
          <Route path="/about" element={<About />} />
          <Route path="/rows" element={<Rows />} />
          <Route path="*" element={<h1>Not found</h1>} />
        </Routes>
      </Suspense>
    </div>
  )
}

export default function App() {
  return (
    <ThemeProvider>
      <Shell />
    </ThemeProvider>
  )
}
