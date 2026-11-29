import { defineConfig } from 'vite'
import react from '@vitejs/plugin-react'
import tailwindcss from '@tailwindcss/vite'
import path from 'path';
import { tanstackRouter } from '@tanstack/router-plugin/vite'

// https://vite.dev/config/
export default defineConfig({
  plugins: [
    tailwindcss(),
    tanstackRouter({
      target: 'react',
      autoCodeSplitting: true,
    }),
    react(),
  ],
  resolve: {
    alias: {
      '@': path.resolve(__dirname, './src'),
    },
  },

  // Mirrors the production routing locally.
  //
  // In production a single CloudFront distribution serves this bundle from S3
  // and forwards /api/* to the ALB, so the app only ever uses relative paths.
  // This proxy reproduces that during development: requests to /api/v1/... are
  // forwarded to the Go backend on localhost:8080, so the same relative URLs
  // work in both environments and nothing has to be swapped at build time
  // beyond VITE_API_BASE_URL.
  server: {
    proxy: {
      '/api': {
        target: 'http://localhost:8080',
        changeOrigin: true,
        // Session cookies are httpOnly and set by the backend, so the proxy
        // must not rewrite their domain.
        cookieDomainRewrite: '',
      },
    },
  },

  build: {
    // Default, stated explicitly because the deploy script and the CI pipeline
    // both sync this directory to S3.
    outDir: 'dist',
    sourcemap: false,
  },
})
