from pydantic_settings import BaseSettings

class Settings(BaseSettings):
    app_name: str = "RESPONSE COMMAND"
    app_version: str = "1.0.0"
    api_prefix: str = "/api"
    cors_origins: list = [
        "http://localhost:3000",
        "http://127.0.0.1:3000",
    ]

settings = Settings()
