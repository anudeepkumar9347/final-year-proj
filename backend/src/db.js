import pg from 'pg'; import {createClient} from 'redis'; import {config} from './config.js';
export const pool=new pg.Pool({connectionString:config.db});
export let redis=null;
export async function connect(){for(let attempt=1;;attempt++){try{await pool.query('SELECT 1');break;}catch(e){if(attempt>=10)throw e;console.warn(`PostgreSQL not ready (attempt ${attempt}/10): ${e.message}`);await new Promise(r=>setTimeout(r,2000));}} try{redis=createClient({url:config.redis}); redis.on('error',()=>{}); await redis.connect();}catch{redis=null; console.warn('Redis unavailable; using PostgreSQL chunk lookup');}}
export const query=(...args)=>pool.query(...args);
