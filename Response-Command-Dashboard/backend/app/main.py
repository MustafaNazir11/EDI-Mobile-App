from fastapi import FastAPI
from fastapi.middleware.cors import CORSMiddleware
from .api.incidents import router as incidents_router
from .core.config import settings
from .database import engine, Base
from .models import incident

# Create database tables
Base.metadata.create_all(bind=engine)

app = FastAPI(
    title=settings.app_name,
    description="Emergency Operations & Incident Management API",
    version=settings.app_version
)

# Configure CORS
app.add_middleware(
    CORSMiddleware,
    allow_origins=settings.cors_origins,
    allow_credentials=True,
    allow_methods=["*"],
    allow_headers=["*"],
)

@app.get("/")
async def root():
    return {
        "message": settings.app_name,
        "subtitle": "Emergency Operations & Incident Management",
        "version": settings.app_version
    }

@app.get(f"{settings.api_prefix}/health")
async def health_check():
    return {"status": "healthy"}

@app.get(f"{settings.api_prefix}")
async def api_root():
    return {
        "message": "API Root",
        "endpoints": {
            "health": f"{settings.api_prefix}/health",
            "incidents": f"{settings.api_prefix}/incidents"
        }
    }

app.include_router(incidents_router, prefix=settings.api_prefix)
