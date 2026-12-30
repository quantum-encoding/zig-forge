import { hydrateRoot } from 'react-dom/client'
import App from './App.jsx'
import './index.css'

hydrateRoot(document.getElementById('root'), <App />, {
  onRecoverableError(e) {
    console.error('hydration', e.message)
  },
})
