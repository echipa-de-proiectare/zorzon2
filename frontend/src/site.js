// The same build serves three hosts; the hostname decides what is shown:
//   zorzon.com.ro            page to choose between the two sites
//   design.zorzon.com.ro     interior design
//   jewelry.zorzon.com.ro    jewelry
// Locally these are localhost, design.localhost and jewelry.localhost,
// which browsers resolve to this machine without any setup.
//
// The Strapi API is admin.<the same root>, unless VITE_API_URL is set at
// build time (locally: http://localhost:1337). So one image works on any
// domain: the production one, and a temporary one before a move.
const { protocol, hostname, port } = window.location;
const SUBDOMAINS = ["design", "jewelry"];

// Temporary hosts on a domain whose certificate covers a single level of
// names join the parts with a hyphen instead of a dot: edp.costico.eu,
// design-edp.costico.eu, jewelry-edp.costico.eu, admin-edp.costico.eu.
const HYPHEN_DOMAINS = [".costico.eu"];
const separator = HYPHEN_DOMAINS.some((domain) => hostname.endsWith(domain)) ? "-" : ".";

const subdomain = SUBDOMAINS.find((name) => hostname.startsWith(`${name}${separator}`));
const rootHost = subdomain ? hostname.slice(subdomain.length + 1) : hostname;
const portSuffix = port ? `:${port}` : "";
const siteUrl = (name) => `${protocol}//${name}${separator}${rootHost}${portSuffix}`;

export const isDesignSite = subdomain === "design";
export const isJewelrySite = subdomain === "jewelry";
export const isChoiceSite = !subdomain;

export const ROOT_URL = `${protocol}//${rootHost}${portSuffix}`;
export const DESIGN_URL = siteUrl("design");
export const JEWELRY_URL = siteUrl("jewelry");
export const API_URL = import.meta.env.VITE_API_URL || siteUrl("admin");

// ZORZON Jewelry is the WhatsApp catalog for now; jewelry.zorzon.com.ro
// says so before sending visitors there
export const WHATSAPP_CATALOG_URL = "https://wa.me/c/40731893528";

// Canonical addresses for SEO, always the production ones
export const SITE_URL = subdomain
  ? `https://${subdomain}.zorzon.com.ro`
  : "https://zorzon.com.ro";

export const SITE_NAME = {
  design: "ZORZON Design",
  jewelry: "ZORZON Jewelry",
}[subdomain] || "ZORZON";

export const DESIGN_INSTAGRAM = "https://www.instagram.com/zorzon.design/";
export const JEWELRY_INSTAGRAM = "https://www.instagram.com/zorzon.jewelry/";
