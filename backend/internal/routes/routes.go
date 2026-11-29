package routes

import (
	"strings"

	"github.com/gin-gonic/gin"
	swaggerFiles "github.com/swaggo/files"
	ginSwagger "github.com/swaggo/gin-swagger"

	"github.com/Innocent9712/much-to-do/Server/MuchToDo/docs"
	"github.com/Innocent9712/much-to-do/Server/MuchToDo/internal/handlers"

	_ "github.com/Innocent9712/much-to-do/Server/MuchToDo/docs"
)

// APIBasePath is the prefix every application route is served under.
//
// This exists because of how the platform routes traffic. A single CloudFront
// distribution fronts both tiers: the default behaviour serves the React build
// from S3, and an ordered behaviour matching /api/* forwards to the ALB in
// front of this service. CloudFront does not strip the matched prefix, so a
// browser request to /api/v1/auth/login arrives here with that exact path.
// Without this group every API call would 404.
const APIBasePath = "/api/v1"

// RegisterRoutes sets up all application routes.
//
// Routes are registered twice over, deliberately:
//
//	/health          - unprefixed, for infrastructure health checks
//	/api/v1/...      - everything the browser calls, via CloudFront
//
// The unprefixed health endpoint matters because the ALB target group and the
// Kubernetes liveness and readiness probes connect straight to the pod. They
// never pass through CloudFront, so they have no /api prefix to send.
func RegisterRoutes(
	router *gin.Engine,
	userHandler *handlers.UserHandler,
	todoHandler *handlers.TodoHandler,
	healthHandler *handlers.HealthHandler,
	authMiddleware gin.HandlerFunc,
) {
	// --- Infrastructure health check -----------------------------------
	// Polled by the ALB target group and by the kubelet. Pings MongoDB, so a
	// 200 means the pod can actually serve requests.
	router.GET("/health", healthHandler.CheckHealth)

	// --- Swagger --------------------------------------------------------
	router.GET("/swagger/*any", func(c *gin.Context) {
		scheme := "http"
		// CloudFront terminates TLS and forwards the original scheme in this
		// header, so without it every generated URL would say http.
		if c.Request.TLS != nil || strings.HasPrefix(c.Request.Header.Get("X-Forwarded-Proto"), "https") {
			scheme = "https"
		}

		docs.SwaggerInfo.Host = c.Request.Host
		docs.SwaggerInfo.Schemes = []string{scheme}

		ginSwagger.WrapHandler(swaggerFiles.Handler)(c)
	})

	// --- Application API ------------------------------------------------
	api := router.Group(APIBasePath)

	// Same handler as the root health route, reachable through CloudFront.
	// This is the endpoint the React health dashboard calls.
	api.GET("/health", healthHandler.CheckHealth)

	authRoutes := api.Group("/auth")
	{
		authRoutes.POST("/register", userHandler.Register)
		authRoutes.POST("/login", userHandler.Login)
		authRoutes.POST("/logout", userHandler.Logout)
		authRoutes.GET("/username-check/:username", userHandler.CheckUsernameAvailability)
	}

	// Protected routes
	protected := api.Group("")
	protected.Use(authMiddleware)
	{
		// Named /tasks rather than /todos to avoid colliding with the
		// frontend's own /todos client-side route.
		taskRoutes := protected.Group("/tasks")
		{
			taskRoutes.POST("", todoHandler.CreateTodo)
			taskRoutes.GET("", todoHandler.GetAllTodos)
			taskRoutes.GET("/:id", todoHandler.GetTodoByID)
			taskRoutes.PUT("/:id", todoHandler.UpdateTodo)
			taskRoutes.DELETE("/:id", todoHandler.DeleteTodo)
		}

		userRoutes := protected.Group("/users")
		{
			userRoutes.GET("/me", userHandler.GetCurrentUser)
			userRoutes.PUT("/me", userHandler.UpdateUser)
			userRoutes.PUT("/me/password", userHandler.ChangePassword)
			userRoutes.DELETE("/me", userHandler.DeleteUser)
		}
	}
}
