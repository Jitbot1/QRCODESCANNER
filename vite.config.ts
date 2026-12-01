import { defineConfig } from 'vite';
import react from '@vitejs/plugin-react';

// https://vitejs.dev/config/
export default defineConfig({
  plugins: [react()],
  define: {
    'import.meta.env.VITE_EMAILJS_SERVICE_ID': JSON.stringify('service_4ywihjg'),
    'import.meta.env.VITE_EMAILJS_TEMPLATE_ID': JSON.stringify('template_37woie2'),
    'import.meta.env.VITE_EMAILJS_PUBLIC_KEY': JSON.stringify('NHFX49V-1QJYQrWMo'),
  },
  server: {
    host: '0.0.0.0',
    port: 3000,
    allowedHosts: true,
  },
  optimizeDeps: {
    exclude: ['lucide-react'],
  },
});
