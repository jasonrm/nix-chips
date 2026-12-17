import { Link } from "react-router";

export function NotFound({ message }: { message?: string }) {
  return (
    <div className="py-8">
      <h1 className="text-2xl font-bold text-app-text mb-2">
        404 — Page not found
      </h1>
      <p className="text-sm text-app-text-muted mb-4">
        {message ?? "The requested documentation page could not be found."}
      </p>
      <Link
        to="/"
        className="inline-block text-sm font-medium text-app-accent hover:underline"
      >
        Back to home
      </Link>
    </div>
  );
}
