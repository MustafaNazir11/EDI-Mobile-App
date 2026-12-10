import sys
sys.path.insert(0, '.')

from sqlalchemy import create_engine
from sqlalchemy.orm import sessionmaker
from app.database import Base, engine, get_db
from app.models.incident import Incident, IncidentType, Priority, Status
from datetime import datetime

def init_database():
    """Initialize the database with tables and sample data."""
    # Create all tables
    Base.metadata.create_all(bind=engine)
    
    print("✓ Database tables created successfully")
    
    # Create session
    SessionLocal = sessionmaker(autocommit=False, autoflush=False, bind=engine)
    db = SessionLocal()
    
    try:
        # Check if data already exists
        existing = db.query(Incident).count()
        if existing > 0:
            print(f"⚠ Database already contains {existing} incidents")
            return
        
        # Add sample data
        sample_incidents = [
            Incident(
                incident_type=IncidentType.FIRE,
                description="Structure fire reported in residential building with visible smoke and flames",
                location_name="123 Main Street, Downtown District",
                latitude=40.7128,
                longitude=-74.0060,
                affected_people=5,
                reporter_name="John Smith",
                reporter_phone="555-0101",
                priority=Priority.CRITICAL,
                status=Status.ACTIVE,
                created_at=datetime(2024, 1, 15, 14, 30, 0)
            ),
            Incident(
                incident_type=IncidentType.MEDICAL,
                description="Cardiac arrest patient reported by bystander at public park",
                location_name="Central Park, East Side",
                latitude=40.7829,
                longitude=-73.9654,
                affected_people=1,
                reporter_name="Sarah Johnson",
                reporter_phone="555-0102",
                priority=Priority.CRITICAL,
                status=Status.UNDER_REVIEW,
                created_at=datetime(2024, 1, 15, 15, 15, 0)
            ),
            Incident(
                incident_type=IncidentType.TRAFFIC,
                description="Multi-vehicle collision on highway with reported injuries",
                location_name="I-95 Northbound at Mile Marker 42",
                latitude=40.6501,
                longitude=-73.9496,
                affected_people=8,
                reporter_name="Michael Chen",
                reporter_phone="555-0103",
                priority=Priority.HIGH,
                status=Status.ACTIVE,
                created_at=datetime(2024, 1, 15, 16, 0, 0)
            ),
            Incident(
                incident_type=IncidentType.FLOOD,
                description="Flash flooding reported in low-lying area after heavy rainfall",
                location_name="River Drive, Near Waterfront",
                latitude=40.7061,
                longitude=-74.0087,
                affected_people=12,
                reporter_name="Emily Davis",
                reporter_phone="555-0104",
                priority=Priority.MEDIUM,
                status=Status.UNDER_REVIEW,
                created_at=datetime(2024, 1, 15, 17, 30, 0)
            ),
            Incident(
                incident_type=IncidentType.ACCIDENT,
                description="Fall from height incident at construction site",
                location_name="Westside Construction Zone, Avenue A",
                latitude=40.7252,
                longitude=-74.0021,
                affected_people=2,
                reporter_name="Robert Wilson",
                reporter_phone="555-0105",
                priority=Priority.HIGH,
                status=Status.ACTIVE,
                created_at=datetime(2024, 1, 15, 18, 45, 0)
            ),
        ]
        
        for incident in sample_incidents:
            db.add(incident)
        
        db.commit()
        print(f"✓ Added {len(sample_incidents)} sample incidents")
        
    except Exception as e:
        db.rollback()
        print(f"✗ Error: {e}")
    finally:
        db.close()

if __name__ == "__main__":
    init_database()
    print("\n✓ Database initialization complete!")
