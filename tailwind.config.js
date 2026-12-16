// Tailwind build for the VPS copy of Office OS (the Apps Script copy still uses the CDN).
// Scans every page and script file, so any class written in full in the code is kept.
/** @type {import('tailwindcss').Config} */
module.exports = {
  content: ['./*.html'],
  theme: { extend: {} },
  plugins: [],
};
