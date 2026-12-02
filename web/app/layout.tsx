import type { Metadata } from 'next';
import Providers from './providers';

export const metadata: Metadata = {
  title: 'Call Transcribe',
  description: 'Transcribe phone call recordings into an operator/client transcript. Audio never leaves your machine.',
};

export default function RootLayout({ children }: Readonly<{ children: React.ReactNode }>) {
  return (
    <html lang="en">
      <body>
        <Providers>{children}</Providers>
      </body>
    </html>
  );
}
