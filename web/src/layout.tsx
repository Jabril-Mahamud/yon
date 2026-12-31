import { useEffect, useState } from "react";
import { Link, Outlet } from "@tanstack/react-router";
import { useMe } from "./queries";

type Theme = "light" | "dark" | "system";

const storedTheme = (): Theme => {
  if (typeof window === "undefined") return "system";
  try {
    return (localStorage.getItem("theme") as Theme) ?? "system";
  } catch {
    return "system";
  }
};

const nav = [
  { to: "/", label: "Platforms", icon: "M12 3 3 8l9 5 9-5-9-5zM3 13l9 5 9-5M3 18l9 5 9-5" },
  { to: "/services", label: "Services", icon: "M4 5h16v5H4zM4 14h16v5H4z" },
  { to: "/deploys", label: "Deploys", icon: "M12 19V5M5 12l7-7 7 7" },
  { to: "/schedules", label: "Schedules", icon: "M12 3a9 9 0 1 0 0 18 9 9 0 0 0 0-18zM12 7v5l3 2" },
] as const;

const Icon = ({ d }: { d: string }) => (
  <svg viewBox="0 0 24 24" aria-hidden>
    <path d={d} />
  </svg>
);

export const Layout = () => {
  const me = useMe();
  const [theme, setTheme] = useState<Theme>(storedTheme);

  useEffect(() => {
    if (theme === "system") document.documentElement.removeAttribute("data-theme");
    else document.documentElement.setAttribute("data-theme", theme);
    try {
      localStorage.setItem("theme", theme);
    } catch {
      // Private mode: the toggle still works for this page load.
    }
  }, [theme]);

  const next: Record<Theme, Theme> = { system: "light", light: "dark", dark: "system" };

  return (
    <div className="shell">
      <aside className="sidebar">
        <Link to="/" className="brand">
          <span className="brand-mark">y</span>
          YON
        </Link>
        <nav>
          {nav.map((n) => (
            <Link key={n.to} to={n.to} className="nav-link" activeOptions={{ exact: true, includeSearch: false }}>
              <Icon d={n.icon} />
              {n.label}
            </Link>
          ))}
        </nav>
        <div className="nav-section">Reference</div>
        <nav>
          <a className="nav-link" href="/api/docs" target="_blank" rel="noreferrer">
            <Icon d="M4 4h12l4 4v12H4zM8 12h8M8 16h5" />
            API docs
          </a>
          {/* The server doesn't serve repo docs, so this goes to GitHub */}
          <a className="nav-link" href="https://github.com/Jabril-Mahamud/yon/blob/main/GLOSSARY.md" target="_blank" rel="noreferrer">
            <Icon d="M4 4h6a2 2 0 0 1 2 2v14a2 2 0 0 0-2-2H4zM20 4h-6a2 2 0 0 0-2 2v14a2 2 0 0 1 2-2h6z" />
            Glossary
          </a>
        </nav>
        <div className="sidebar-foot">
          <button className="ghost" onClick={() => setTheme(next[theme])} title="Theme">
            Theme: {theme}
          </button>
        </div>
      </aside>
      <div className="main">
        <div className="topbar">
          {me.data && !me.data.deploysEnabled && (
            <span className="banner">Deploys are off on this cluster: no push token.</span>
          )}
          <span className="spacer" />
          {/* "local" is the default, so naming it says nothing */}
          {me.data && me.data.site !== "local" && <span className="who">site {me.data.site}</span>}
          {me.data && (
            <span className="who">
              {me.data.user}
              <span className={`role ${me.data.admin ? "role-admin" : ""}`}>{me.data.admin
                  ? "admin"
                  : Object.entries(me.data.roles)
                      .map(([p, r]) => `${p} ${r}`)
                      .join(", ") || "no access"}
              </span>
            </span>
          )}
          <a className="ghost" href="/oauth2/sign_out">
            Sign out
          </a>
        </div>
        <Outlet />
      </div>
    </div>
  );
};
