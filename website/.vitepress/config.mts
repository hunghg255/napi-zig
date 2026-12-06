import { defineConfig, type DefaultTheme } from 'vitepress'
const repo = 'https://github.com/hunghg255/napi-zig'
const version = '1.24.0'

function guideSidebar(prefix = ''): DefaultTheme.SidebarItem[] {
  return [
    {
      text: 'Introduction',
      items: [
        { text: 'What is napi-zig?', link: `${prefix}/guide/introduction` },
        { text: 'Getting started', link: `${prefix}/guide/getting-started` },
      ],
    },
    {
      text: 'Guide',
      items: [
        { text: 'Functions & type mapping', link: '/guide/functions' },
        { text: 'Errors', link: '/guide/errors' },
        { text: 'Objects, unions & enums', link: '/guide/objects' },
        { text: 'Classes', link: '/guide/classes' },
        { text: 'Async tasks', link: '/guide/async' },
        { text: 'Threads & callbacks', link: '/guide/threads' },
        { text: 'Iterators & streams', link: '/guide/streams' },
        { text: 'Buffers & typed arrays', link: '/guide/buffers' },
        { text: 'External, Captured, WeakRef, Symbol', link: '/guide/values' },
        { text: 'Namespaces & napi_init', link: '/guide/namespaces' },
        { text: 'TypeScript declarations', link: '/guide/typescript' },
        { text: 'Allocators & memory', link: '/guide/memory' },
      ],
    },
    {
      text: 'Platforms',
      items: [
        { text: 'WebAssembly', link: '/guide/webassembly' },
        { text: 'Electron', link: '/guide/electron' },
        { text: 'Bun & Deno', link: '/guide/bun-deno' },
        { text: 'Cross-compiling & the CLI', link: '/guide/cli' },
        { text: 'Zig toolchain notes', link: '/guide/toolchain' },
      ],
    },
    {
      text: 'More',
      items: [
        { text: 'Migrating from napi-rs', link: '/migrating-from-napi-rs' },
        { text: 'Benchmarks', link: '/benchmarks' },
        { text: 'API reference', link: '/reference/api' },
        { text: 'Contributing', link: '/contributing' },
        { text: 'Changelog', link: '/changelog' },
      ],
    },
  ]
}

const sidebarEn = guideSidebar()
const sidebarVi = guideSidebar('/vi')
sidebarVi[0] = {
  text: 'Giới thiệu',
  items: [
    { text: 'napi-zig là gì?', link: '/vi/guide/introduction' },
    { text: 'Bắt đầu', link: '/vi/guide/getting-started' },
  ],
}
sidebarVi[1] = { ...sidebarVi[1], text: 'Hướng dẫn (tiếng Anh)' }
sidebarVi[2] = { ...sidebarVi[2], text: 'Nền tảng (tiếng Anh)' }
sidebarVi[3] = { ...sidebarVi[3], text: 'Thêm (tiếng Anh)' }

export default defineConfig({
  title: 'napi-zig',
  description: 'Node.js native addons in plain Zig: bindings, TypeScript declarations and npm packaging derived at compile time.',
  base: '/napi-zig/',
  cleanUrls: true,
  // The site is built from shallow clones in CI: git history is not there.
  lastUpdated: false,
  // Fragments included by other pages are not pages themselves.
  srcExclude: ['**/_*.md', 'README.md'],
  head: [
    ['link', { rel: 'icon', type: 'image/svg+xml', href: '/napi-zig/logo.svg' }],
    ['meta', { name: 'theme-color', content: '#f7a41d' }],
  ],
  sitemap: { hostname: 'https://hunghg255.github.io/napi-zig/' },
  markdown: {
    theme: { light: 'github-light', dark: 'github-dark' },
  },
  themeConfig: {
    logo: '/logo.svg',
    socialLinks: [
      { icon: 'github', link: repo },
      { icon: 'npm', link: 'https://www.npmjs.com/package/@hunghg255/napi-zig-cli' },
    ],
    editLink: {
      // Serialized for the client: no outside references. Pages generated
      // by scripts/sync.mjs name their source file in the frontmatter.
      pattern: ({ filePath, frontmatter }) =>
        `https://github.com/hunghg255/napi-zig/edit/main/${frontmatter.source ?? `website/${filePath}`}`,
      text: 'Edit this page on GitHub',
    },
    search: {
      provider: 'local',
      options: {
        locales: {
          vi: {
            translations: {
              button: { buttonText: 'Tìm kiếm', buttonAriaLabel: 'Tìm kiếm' },
              modal: {
                noResultsText: 'Không có kết quả cho',
                resetButtonTitle: 'Xoá',
                footer: { selectText: 'chọn', navigateText: 'di chuyển', closeText: 'đóng' },
              },
            },
          },
        },
      },
    },
    footer: {
      message: 'Released under the MIT License.',
      copyright: 'Copyright © napi-zig contributors',
    },
  },
  locales: {
    root: {
      label: 'English',
      lang: 'en-US',
      themeConfig: {
        nav: [
          { text: 'Guide', link: '/guide/getting-started', activeMatch: '/guide/' },
          { text: 'API', link: '/reference/api' },
          { text: 'Migrating from napi-rs', link: '/migrating-from-napi-rs' },
          {
            text: `v${version}`,
            items: [
              { text: 'Changelog', link: '/changelog' },
              { text: 'Benchmarks', link: '/benchmarks' },
              { text: 'Contributing', link: '/contributing' },
            ],
          },
        ],
        sidebar: {
          '/': sidebarEn,
        },
      },
    },
    vi: {
      label: 'Tiếng Việt',
      lang: 'vi-VN',
      title: 'napi-zig',
      description: 'Viết native addon cho Node.js bằng Zig thuần: binding, khai báo TypeScript và đóng gói npm được sinh lúc biên dịch.',
      themeConfig: {
        nav: [
          { text: 'Hướng dẫn', link: '/vi/guide/getting-started', activeMatch: '/vi/guide/' },
          { text: 'API', link: '/reference/api' },
          { text: 'Chuyển từ napi-rs', link: '/migrating-from-napi-rs' },
          {
            text: `v${version}`,
            items: [
              { text: 'Changelog', link: '/changelog' },
              { text: 'Benchmark', link: '/benchmarks' },
              { text: 'Đóng góp', link: '/contributing' },
            ],
          },
        ],
        sidebar: {
          '/vi/': sidebarVi,
        },
        editLink: {
          pattern: ({ filePath }) => `https://github.com/hunghg255/napi-zig/edit/main/website/${filePath}`,
          text: 'Sửa trang này trên GitHub',
        },
        outline: { label: 'Trên trang này' },
        docFooter: { prev: 'Trang trước', next: 'Trang sau' },
        darkModeSwitchLabel: 'Giao diện',
        sidebarMenuLabel: 'Menu',
        returnToTopLabel: 'Lên đầu trang',
        langMenuLabel: 'Đổi ngôn ngữ',
      },
    },
  },
})
