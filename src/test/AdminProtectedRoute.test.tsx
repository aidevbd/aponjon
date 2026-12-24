import { beforeEach, describe, expect, it, vi } from "vitest";
import { render, screen } from "@testing-library/react";
import { MemoryRouter, Route, Routes } from "react-router-dom";
import { AdminProtectedRoute } from "@/components/AdminProtectedRoute";

const supabaseMocks = vi.hoisted(() => ({
  getSession: vi.fn(),
  onAuthStateChange: vi.fn(),
  rpc: vi.fn(),
}));

vi.mock("@/integrations/supabase/client", () => ({
  supabase: {
    auth: {
      getSession: supabaseMocks.getSession,
      onAuthStateChange: supabaseMocks.onAuthStateChange,
    },
    rpc: supabaseMocks.rpc,
  },
}));

describe("AdminProtectedRoute", () => {
  beforeEach(() => {
    vi.clearAllMocks();
    supabaseMocks.getSession.mockResolvedValue({
      data: { session: { user: { id: "signed-in-user" } } },
      error: null,
    });
    supabaseMocks.onAuthStateChange.mockReturnValue({
      data: { subscription: { unsubscribe: vi.fn() } },
    });
  });

  const renderRoutes = () => render(
    <MemoryRouter initialEntries={["/admin/dashboard"]}>
      <Routes>
        <Route
          path="/admin/dashboard"
          element={
            <AdminProtectedRoute>
              <div data-testid="protected-dashboard">Admin dashboard</div>
            </AdminProtectedRoute>
          }
        />
        <Route path="/admin" element={<div data-testid="admin-login">Admin login</div>} />
      </Routes>
    </MemoryRouter>,
  );

  it("redirects a signed-in non-admin away from the dashboard", async () => {
    supabaseMocks.rpc.mockResolvedValue({ data: false, error: null });

    renderRoutes();

    expect(await screen.findByTestId("admin-login")).toBeInTheDocument();
    expect(screen.queryByTestId("protected-dashboard")).not.toBeInTheDocument();
  });

  it("shows the dashboard only after the server confirms admin access", async () => {
    supabaseMocks.rpc.mockResolvedValue({ data: true, error: null });

    renderRoutes();

    expect(await screen.findByTestId("protected-dashboard")).toBeInTheDocument();
    expect(screen.queryByTestId("admin-login")).not.toBeInTheDocument();
    expect(supabaseMocks.rpc).toHaveBeenCalledWith("is_current_user_admin");
  });
});