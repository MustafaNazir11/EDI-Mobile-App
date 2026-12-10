# INCIDENT RESPONSE & EMERGENCY OPERATIONS DASHBOARD

A professional emergency operations management system for monitoring and responding to incidents.

## Overview

RESPONSE COMMAND is a comprehensive dashboard for emergency incident management, designed for operations centers and emergency response teams.

## Technology Stack

### Frontend
- React 18
- Vite (build tool)
- TypeScript
- Tailwind CSS
- Lucide React Icons
- React Router
- Leaflet + OpenStreetMap

### Backend
- Python
- FastAPI
- Pydantic
- SQLAlchemy
- SQLite

## Project Structure

```
Dashboard/
├── frontend/
│   ├── src/
│   │   ├── components/
│   │   │   ├── layout/
│   │   │   └── common/
│   │   ├── pages/
│   │   ├── services/
│   │   ├── types/
│   │   └── utils/
│   ├── package.json
│   └── ...
└── backend/
    ├── app/
    │   ├── api/
    │   ├── core/
    │   ├── models/
    │   ├── schemas/
    │   ├── database.py
    │   └── main.py
    └── requirements.txt
```

## Installation

### Backend Setup

1. Navigate to the backend directory:
```bash
cd backend
```

2. Create a virtual environment:
```bash
python -m venv venv
```

3. Activate the virtual environment:
```bash
# Windows
venv\Scripts\activate

# macOS/Linux
source venv/bin/activate
```

4. Install dependencies:
```bash
pip install -r requirements.txt
```

5. Run the backend server:
```bash
uvicorn app.main:app --host 0.0.0.0 --port 8000 --reload
```

The API will be available at: `http://localhost:8000`

### Frontend Setup

1. Navigate to the frontend directory:
```bash
cd frontend
```

2. Install dependencies:
```bash
npm install
```

3. Run the development server:
```bash
npm run dev
```

The application will be available at: `http://localhost:3000`

## API Documentation

Once the backend is running, visit:
- Swagger UI: `http://localhost:8000/docs`
- ReDoc: `http://localhost:8000/redoc`

## Features

### Phase 1 (Current)
- Professional emergency operations dashboard
- Incident overview with KPI cards
- Incident management and tracking
- Interactive live map with incident markers
- Priority-based incident categorization
- Authority notification interface (placeholder)
- Settings and configuration

### Upcoming Phases
- Real-time WebSocket updates
- Mobile application integration
- Email/SMS notification delivery
- Authentication and user management
- Advanced analytics and reporting

## Environment Variables

### Backend (.env)
```env
APP_NAME="RESPONSE COMMAND"
APP_VERSION="1.0.0"
API_PREFIX="/api"
HOST="0.0.0.0"
PORT=8000
```

### Frontend (.env)
```env
VITE_API_URL=http://localhost:8000/api
```

## Database

The application uses SQLite for data persistence:
- Database path: `backend/app/data/incidents.db`
- Database is automatically created on first run
- Schema includes incident tracking with priority, status, and metadata

## Browser Support

- Chrome (latest)
- Firefox (latest)
- Safari (latest)
- Edge (latest)

## Notes

- This is a Phase 1 prototype intended for demonstration purposes
- Sample data is used for frontend demonstration
- Production deployment requires additional security measures
- Not for use in actual emergency operations without proper testing

## License

MIT License - For educational and demonstration purposes
