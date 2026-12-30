import { version } from 'react'
import './About.css'

export default function About() {
  return (
    <main>
      <h1>About</h1>
      <p className="about" id="about">Loaded on demand, with React {version}.</p>
    </main>
  )
}
