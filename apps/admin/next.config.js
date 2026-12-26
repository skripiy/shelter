// ADMIN_STATIC=1 → статична збірка в out/ для роздачі nginx-ом за адресою /admin/
// (deploy/build.sh). Без неї — standalone-сервер для Docker, як раніше.
const isStatic = process.env.ADMIN_STATIC === '1';

/** @type {import('next').NextConfig} */
const nextConfig = {
  ...(isStatic
    ? { output: 'export', basePath: '/admin', trailingSlash: true }
    : { output: 'standalone' }),
  transpilePackages: ['@shelter-accord/core'],
  // Не валимо production-збірку на помилках типів/лінту — їх можна
  // перевіряти окремо через `npm run type-check` / `npm run lint`.
  typescript: { ignoreBuildErrors: true },
  eslint: { ignoreDuringBuilds: true },
  // react-admin 5 — ESM ("type": "module"), а іконки MUI v5 — CommonJS: default-імпорт
  // дає об'єкт замість компонента (React error #130). Беремо ESM-версію іконок.
  webpack: (config) => {
    config.resolve.alias['@mui/icons-material'] = '@mui/icons-material/esm';
    return config;
  },
};

module.exports = nextConfig;
