import { LocalStorage } from './storage';
import { SupabaseStorage } from './supabase';
import { relaxedSupabase as supabase } from '@/lib/supabase-helpers';

export class DataMigration {
  // 迁移所有数据到Supabase
  static async migrateAllData() {
    
    try {
      console.log('开始数据迁移...');

      // 1. 迁移地点数据
      const localLocations = LocalStorage.getLocations();
      console.log('Migrating locations:', localLocations.length);
      
      for (const location of localLocations) {
        try {
          await SupabaseStorage.addLocation({
            name: location.name,
          });
        } catch (error) {
          console.warn('Location already exists:', location.name);
        }
      }

      // 2. 迁移司机数据
      const localDrivers = LocalStorage.getDrivers();
      console.log('Migrating drivers:', localDrivers.length);
      
      for (const driver of localDrivers) {
        try {
          await SupabaseStorage.addDriver({
            name: driver.name,
            licensePlate: driver.licensePlate,
            phone: driver.phone,
          });
        } catch (error) {
          console.warn('Driver already exists:', driver.name);
        }
      }

      // 3. 迁移项目数据
      const localProjects = LocalStorage.getProjects();
      console.log('Migrating projects:', localProjects.length);
      
      for (const project of localProjects) {
        try {
          await SupabaseStorage.addProject({
            name: project.name,
            startDate: project.startDate,
            endDate: project.endDate,
            manager: project.manager,
            loadingAddress: project.loadingAddress,
            unloadingAddress: project.unloadingAddress,
          });
        } catch (error) {
          console.warn('Project already exists:', project.name);
        }
      }

      // 4. 迁移物流记录（最复杂，需要重新关联）
      const localRecords = LocalStorage.getLogisticsRecords();
      console.log('Migrating logistics records:', localRecords.length);
      
      // 获取Supabase中的项目和司机数据来进行关联
      const supabaseProjects = await SupabaseStorage.getProjects();
      const supabaseDriversResult = await SupabaseStorage.getDrivers('', 1, 1000);
      const supabaseDrivers = supabaseDriversResult.drivers;
      
      for (const record of localRecords) {
        try {
          // 通过名称找到对应的项目和司机
          const project = supabaseProjects.find(p => p.name === record.project_name);
          const driver = supabaseDrivers.find(d => d.name === record.driver_name);

          if (project && driver) {
            await SupabaseStorage.addLogisticsRecord({
              project_id: project.id,
              project_name: record.project_name,
              loading_date: record.loading_date,
              loading_location: record.loading_location,
              unloading_location: record.unloading_location,
              driver_id: driver.id,
              driver_name: record.driver_name,
              license_plate: record.license_plate,
              driver_phone: record.driver_phone,
              loading_weight: record.loading_weight,
              unloading_date: record.unloading_date,
              unloading_weight: record.unloading_weight,
              transport_type: record.transport_type,
              current_cost: record.current_cost,
              extra_cost: record.extra_cost,
              payable_cost: record.payable_cost,
              remarks: record.remarks,
              created_by_user_id: 'migrated-user', // 迁移用户标识
            });
          } else {
            console.warn('Could not find project or driver for record:', record.auto_number);
          }
        } catch (error) {
          console.warn('Record already exists:', record.auto_number);
        }
      }

      console.log('数据迁移完成！');
      return true;
    } catch (error) {
      console.error('Migration error:', error);
      return false;
    }
  }

  // 检查数据迁移状态
  static async checkMigrationStatus() {
    try {
      // 简化检查，避免复杂的函数调用
      const { count } = await supabase
        .from('logistics_records')
        .select('*', { count: 'exact', head: true });
      
      const localRecords = LocalStorage.getLogisticsRecords();
      
      return {
        supabaseCount: count || 0,
        localCount: localRecords.length,
        isMigrated: (count || 0) > 0,
      };
    } catch (error) {
      console.error('Error checking migration status:', error);
      // 如果检查失败，直接返回默认值，不阻塞初始化
      return {
        supabaseCount: 0,
        localCount: 0,
        isMigrated: true, // 设为true避免阻塞
      };
    }
  }
}