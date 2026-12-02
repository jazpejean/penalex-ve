import type { MetadataRoute } from 'next';

const BASE = 'https://penalexve.com';

export default function sitemap(): MetadataRoute.Sitemap {
  const ahora = new Date();
  const estaticas: MetadataRoute.Sitemap = [
    { url: `${BASE}/`, lastModified: ahora, changeFrequency: 'daily', priority: 1 },
    { url: `${BASE}/sentencias`, lastModified: ahora, changeFrequency: 'daily', priority: 0.9 },
    { url: `${BASE}/leyes`, lastModified: ahora, changeFrequency: 'weekly', priority: 0.9 },
    { url: `${BASE}/tribunales`, lastModified: ahora, changeFrequency: 'monthly', priority: 0.7 },
    { url: `${BASE}/articulos`, lastModified: ahora, changeFrequency: 'weekly', priority: 0.8 },
    { url: `${BASE}/dosimetria`, lastModified: ahora, changeFrequency: 'monthly', priority: 0.6 },
    { url: `${BASE}/prescripcion`, lastModified: ahora, changeFrequency: 'monthly', priority: 0.6 },
  ];
  return estaticas;
}
