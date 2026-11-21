import { createFileRoute } from '@tanstack/react-router'

export const Route = createFileRoute('/')({
  component: () => (
    <div className="flex h-full items-center justify-center text-th_base-secondary">
      Please select a screen from the sidebar.
    </div>
  ),
})
