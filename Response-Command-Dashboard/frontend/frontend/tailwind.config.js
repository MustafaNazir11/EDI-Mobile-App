/** @type {import('tailwindcss').Config} */
export default {
  content: [
    "./index.html",
    "./src/**/*.{js,ts,jsx,tsx}",
  ],
  theme: {
    extend: {
      colors: {
        primary: {
          DEFAULT: '#111827',
          dark: '#0F141D',
        },
        accent: {
          DEFAULT: '#2563EB',
        },
        critical: '#DC2626',
        high: '#F97316',
        medium: '#F59E0B',
        low: '#10B981',
        text: {
          primary: '#1E293B',
          secondary: '#64748B',
        }
      },
      fontFamily: {
        sans: ['Inter', 'system-ui', 'sans-serif'],
      },
    },
  },
  plugins: [],
}
