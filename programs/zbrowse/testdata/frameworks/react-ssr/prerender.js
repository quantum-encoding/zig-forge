// Puts the server's HTML into the built page, as a server would for each request.
import { readFileSync, writeFileSync } from 'node:fs'
import { render } from './build-server/server.js'

const page = readFileSync('dist/index.html', 'utf8')
writeFileSync('dist/index.html', page.replace('<!--app-->', () => render()))
