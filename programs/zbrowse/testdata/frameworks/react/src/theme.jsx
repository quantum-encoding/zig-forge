import { createContext, useContext, useMemo, useState } from 'react'

const Theme = createContext({ dark: false, flip() {} })

export function ThemeProvider({ children }) {
  const [dark, setDark] = useState(false)
  const value = useMemo(() => ({ dark, flip: () => setDark((d) => !d) }), [dark])
  return <Theme value={value}>{children}</Theme>
}

export const useTheme = () => useContext(Theme)
