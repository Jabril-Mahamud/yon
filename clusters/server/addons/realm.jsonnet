// The server's own yon realm: Kind's realm.yaml (clients, mappers) on the
// server's hosts, without Kind's fixtures or the homelab's people and platforms.
// One owner in yon-admins, who must set up TOTP at first login; no
// self-registration, no password grant, and lockout after failed logins.
// Realm settings only seed an empty Keycloak DB; app-clients.sh re-applies
// registration and TOTP on every yon up.
local server = import 'server.libsonnet';
local cm = server.docs(importstr '../../../addons/keycloak/realm.yaml')[0];
local kind = std.parseJson(cm.data['yon-realm.json']);
local realm = kind + {
  registrationAllowed: false,
  bruteForceProtected: true,
  // yon-admins runs the cluster; <platform>-* are the business's roles (charts/yon-project)
  groups: [{ name: 'yon-admins' }] + [{ name: server.platform + '-' + r } for r in ['admin', 'member', 'viewer']],
  users: [{
    // Fixed, like Kind's: a new id would be a new `sub` for Grafana
    id: 'af57636f-7637-4045-9c94-4808476bf7c6',
    username: 'owner',
    enabled: true,
    email: server.acmeEmail,
    emailVerified: true,
    credentials: [{ type: 'password', value: '${YON_USER_PASSWORD}', temporary: false }],
    requiredActions: ['CONFIGURE_TOTP'],
    groups: ['/yon-admins'],
  }],
  clients: [c { directAccessGrantsEnabled: false } for c in kind.clients],
};
cm { data: { 'yon-realm.json': std.manifestJsonEx(realm, '  ') } }
