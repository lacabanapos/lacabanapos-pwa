/** Devuelve el problema de una clave nueva, o '' si sirve. */
export function weakPassword(password: string, role: string): string {
  const minimum = ['ADMIN', 'OWNER', 'CAJA'].includes(role) ? 6 : 4;
  if (password.length < minimum) return `La clave debe tener al menos ${minimum} caracteres.`;
  const steps = [...password].slice(1).map((char, i) => char.charCodeAt(0) - password.charCodeAt(i));
  if (steps.every(step => step === steps[0]) && Math.abs(steps[0]) <= 1) return 'Esa clave es muy fácil de adivinar. Evita 1234, 0000 o similares.';
  return '';
}
