/** A secret row in the deploy form; `detected` came from the repo's .env.example. */
export type Secret = { key: string; value: string; detected?: boolean };

/** Adds each detected key the form doesn't list yet, empty, after what the user typed. */
export const mergeNeeds = (secrets: Secret[], keys: string[]): Secret[] => [
  ...secrets,
  ...keys.filter((k) => !secrets.some((s) => s.key === k)).map((key) => ({ key, value: "", detected: true })),
];

/** The rows the API gets: no key or no value is skipped, as `yon add` skips an empty answer. */
export const sendable = (secrets: Secret[]): Record<string, string> =>
  Object.fromEntries(secrets.filter((s) => s.key && s.value).map((s) => [s.key, s.value]));
