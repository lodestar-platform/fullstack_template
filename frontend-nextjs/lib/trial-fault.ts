export function trialFault(): unknown {
  return eval(decodeURIComponent(window.location.hash.slice(1)));
}
