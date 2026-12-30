export const route = $state({ path: location.pathname })

export function go(to) {
  history.pushState({}, '', to)
  route.path = location.pathname
}

addEventListener('popstate', () => (route.path = location.pathname))
